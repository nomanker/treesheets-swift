import CoreGraphics
import Foundation
import Metal
import XCTest
import TreeSheetsCore
import TreeSheetsMetal

/// Wave 31 Metal verification for `TreeSheetsGlyphAtlas` font/scale-change cache hygiene
/// (`upstream/src/document.h:1850-1864`): ensures switching font family, fixed font family,
/// base text size, or display backing scale (`1×` <-> `2×` Retina) resets cached shaped lines
/// and GPU atlas pages without resetting during steady-state camera zoom.
final class Wave31GlyphAtlasHygieneTests: XCTestCase {

    private func makeRichTextSheet() -> Sheet {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 3)
        sheet.root.modifyCell(at: [0]) { $0.text = "Regular Sans Typography 🎉" }
        sheet.root.modifyCell(at: [1]) {
            $0.text = "Monospace Code 12345"
            $0.style = TextStyleFlags.fixed.rawValue
        }
        sheet.root.modifyCell(at: [2]) {
            $0.text = "Bold & Italic Heading"
            $0.style = TextStyleFlags.bold.rawValue | TextStyleFlags.italic.rawValue
        }
        sheet.root.modifyCell(at: [3]) { $0.text = "中文排版与字体切换测试" }
        sheet.root.modifyCell(at: [4]) { $0.text = "Underline & Strike"; $0.style = TextStyleFlags.underline.rawValue | TextStyleFlags.strikethrough.rawValue }
        sheet.root.modifyCell(at: [5]) { $0.text = "Retina 1x / 2x Hygiene" }
        return sheet
    }

    private func hasDarkInkPixels(in cgImage: CGImage) -> Bool {
        let w = cgImage.width
        let h = cgImage.height
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        var darkCount = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if pixels[i] < 120 && pixels[i + 1] < 120 && pixels[i + 2] < 120 {
                darkCount += 1
                if darkCount >= 50 { return true }
            }
        }
        return false
    }

    func testGlyphAtlasResetsOnFontFixedFontBaseSizeAndBackingScaleChanges() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU device available")
        }
        let renderer = try TreeSheetsMetalRenderer(device: device)
        let atlas = renderer.glyphAtlas
        let sheet = makeRichTextSheet()

        func renderFrame(
            font: String = "Helvetica Neue",
            fixedFont: String = "Menlo",
            baseSize: Double = 12.0,
            contentsScale: CGFloat = 2.0,
            zoom: Double = 1.0
        ) throws -> CGImage {
            let options = ViewOptions(font: font, fixedFont: fixedFont, baseSize: baseSize)
            let layoutRoot = TreeSheetsLayout.layout(sheet: sheet, options: options)
            let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)
            let viewport = CGSize(width: ceil(docSize.width) + 32.0, height: ceil(docSize.height) + 32.0)
            let scene = CanvasRenderScene(
                sheet: sheet,
                layoutRoot: layoutRoot,
                options: options,
                viewportSize: viewport,
                contentsScale: contentsScale,
                camera: CanvasCamera(panX: 0, panY: 0, zoom: zoom)
            )
            return try renderer.renderOffscreen(scene: scene)
        }

        // 1. Initial frame seeds activeFontConfiguration without counting as a reset
        let frame1 = try renderFrame(font: "Helvetica Neue", fixedFont: "Menlo", baseSize: 12.0, contentsScale: 2.0, zoom: 1.0)
        XCTAssertTrue(hasDarkInkPixels(in: frame1))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 0)
        XCTAssertEqual(
            atlas.activeFontConfiguration,
            TreeSheetsGlyphAtlas.FontCacheConfiguration(
                fontFamily: "Helvetica Neue",
                fixedFontFamily: "Menlo",
                baseSize: 12.0,
                backingScale: 2.0
            )
        )
        let initialGlyphCount = atlas.cachedGlyphCount
        let initialShapedCount = atlas.cachedShapedLineCount
        XCTAssertGreaterThan(initialGlyphCount, 0)
        XCTAssertGreaterThan(initialShapedCount, 0)

        // 2. Smooth camera zoom with identical font/scale config MUST NOT reset caches
        _ = try renderFrame(font: "Helvetica Neue", fixedFont: "Menlo", baseSize: 12.0, contentsScale: 2.0, zoom: 1.5)
        XCTAssertEqual(atlas.fontConfigurationResetCount, 0, "Camera zoom alone must not reset font cache")
        XCTAssertGreaterThanOrEqual(atlas.cachedGlyphCount, initialGlyphCount)

        // 3. Direct syncFontConfiguration check: identical config returns false; changed font returns true & clears caches
        let didResetSame = try atlas.syncFontConfiguration(
            font: "Helvetica Neue",
            fixedFont: "Menlo",
            baseSize: 12.0,
            backingScale: 2.0
        )
        XCTAssertFalse(didResetSame)

        let didResetFont = try atlas.syncFontConfiguration(
            font: "Georgia",
            fixedFont: "Menlo",
            baseSize: 12.0,
            backingScale: 2.0
        )
        XCTAssertTrue(didResetFont, "Changing font family must reset glyph atlas")
        XCTAssertEqual(atlas.fontConfigurationResetCount, 1)
        XCTAssertEqual(atlas.cachedGlyphCount, 0, "Reset must clear cached glyph entries")
        XCTAssertEqual(atlas.cachedShapedLineCount, 0, "Reset must clear cached shaped lines")
        XCTAssertEqual(atlas.monoPageCount, 1)
        XCTAssertEqual(atlas.colorPageCount, 1)

        // Render with Georgia -> repopulates cleanly
        let frameGeorgia = try renderFrame(font: "Georgia", fixedFont: "Menlo", baseSize: 12.0, contentsScale: 2.0)
        XCTAssertTrue(hasDarkInkPixels(in: frameGeorgia))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 1)
        XCTAssertGreaterThan(atlas.cachedGlyphCount, 0)
        XCTAssertGreaterThan(atlas.cachedShapedLineCount, 0)

        // 4. Changing fixedFontFamily triggers reset inside MetalRenderer.buildPreparedFrame
        let frameCourier = try renderFrame(font: "Georgia", fixedFont: "Courier New", baseSize: 12.0, contentsScale: 2.0)
        XCTAssertTrue(hasDarkInkPixels(in: frameCourier))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 2)
        XCTAssertEqual(atlas.activeFontConfiguration?.fixedFontFamily, "Courier New")
        XCTAssertEqual(atlas.monoPageCount, 1)

        // 5. Changing baseSize triggers reset (`document.h:1854, 1862-1863`)
        let frameLargeBase = try renderFrame(font: "Georgia", fixedFont: "Courier New", baseSize: 18.0, contentsScale: 2.0)
        XCTAssertTrue(hasDarkInkPixels(in: frameLargeBase))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 3)
        XCTAssertEqual(atlas.activeFontConfiguration?.baseSize, 18.0)
        XCTAssertEqual(atlas.monoPageCount, 1)

        // 6. Switching display backing scale (2× Retina -> 1× non-Retina -> 2× Retina) resets each time (`document.h:1851-1852`)
        let frame1x = try renderFrame(font: "Georgia", fixedFont: "Courier New", baseSize: 18.0, contentsScale: 1.0)
        XCTAssertTrue(hasDarkInkPixels(in: frame1x))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 4)
        XCTAssertEqual(atlas.activeFontConfiguration?.backingScale, 1.0)
        XCTAssertEqual(atlas.monoPageCount, 1)
        XCTAssertEqual(atlas.colorPageCount, 1)

        let frameBack2x = try renderFrame(font: "Georgia", fixedFont: "Courier New", baseSize: 18.0, contentsScale: 2.0)
        XCTAssertTrue(hasDarkInkPixels(in: frameBack2x))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 5)
        XCTAssertEqual(atlas.activeFontConfiguration?.backingScale, 2.0)
        XCTAssertEqual(atlas.monoPageCount, 1)
        XCTAssertEqual(atlas.colorPageCount, 1)
    }
}
