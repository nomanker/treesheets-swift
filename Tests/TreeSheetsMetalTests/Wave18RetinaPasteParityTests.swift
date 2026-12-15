import AppKit
import XCTest
import TreeSheetsCore
import TreeSheetsMetal

/// Wave 18 regression tests verifying standalone `MetalCanvasView` Retina image paste
/// and `public.jpeg` parity against `GetImageFromMacClipboard()` (`upstream/src/macos.mm:4-41`).
@MainActor
final class Wave18RetinaPasteParityTests: XCTestCase {

    private func makeBitmapRep(pixelWidth: Int, pixelHeight: Int, pointWidth: CGFloat, pointHeight: CGFloat) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = NSSize(width: pointWidth, height: pointHeight)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: pointWidth, height: pointHeight).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// Verifies `upstream/src/macos.mm:4-41`:
    /// 1. Retina 2× PNG screenshot pasted into standalone `MetalCanvasView` preserves `scale == 2.0`
    ///    and logical display size (`100×50` pt for `200×100` px).
    /// 2. `public.jpeg` pasteboard item (with no PNG/TIFF) is accepted and stored as `.jpeg`.
    /// 3. TIFF-only fallback is decoded to `.png` while preserving Retina scale.
    func testStandaloneMetalCanvasRetinaPNGPublicJPEGAndTIFFPasteParity() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 1))
        let canvas = MetalCanvasView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), document: doc)

        // 1. 2x Retina PNG (`200x100` pixels, `100x50` pt logical size -> `scale == 2.0`)
        let retinaRep = try makeBitmapRep(pixelWidth: 200, pixelHeight: 100, pointWidth: 100, pointHeight: 50)
        let pngData = try XCTUnwrap(retinaRep.representation(using: .png, properties: [:]))
        let retinaImage = NSImage(size: NSSize(width: 100, height: 50))
        retinaImage.addRepresentation(retinaRep)

        pb.clearContents()
        let pngItem = NSPasteboardItem()
        XCTAssertTrue(pngItem.setData(pngData, forType: .png))
        if let tiffData = retinaImage.tiffRepresentation {
            _ = pngItem.setData(tiffData, forType: .tiff)
        }
        XCTAssertTrue(pb.writeObjects([pngItem]))

        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        canvas.pasteFromPasteboard(pasteboard: pb)

        let cell0ImgIdx = try XCTUnwrap(doc.doc.cell(at: [0])?.image)
        XCTAssertGreaterThanOrEqual(cell0ImgIdx, 0)
        let pastedPNG = doc.doc.images[cell0ImgIdx]
        XCTAssertEqual(pastedPNG.format, .png)
        XCTAssertEqual(pastedPNG.scale, 2.0, accuracy: 0.01, "Standalone MetalCanvasView must preserve 2x Retina scale (`macos.mm:15-29`)")
        let (pxW, pxH) = TreeSheetsPictures.pixels(pastedPNG)
        XCTAssertEqual(pxW, 200)
        XCTAssertEqual(pxH, 100)
        let viewScale = TreeSheetsPictures.pictureViewScale(pastedPNG, pathDepth: 1, viewDepth: 0)
        XCTAssertEqual(Double(pxW) / viewScale, 100.0, accuracy: 1.0)
        XCTAssertEqual(Double(pxH) / viewScale, 50.0, accuracy: 1.0)

        // 2. `public.jpeg` only (`macos.mm:9`)
        let jpegRep = try makeBitmapRep(pixelWidth: 120, pixelHeight: 80, pointWidth: 60, pointHeight: 40)
        let jpegData = try XCTUnwrap(jpegRep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
        pb.clearContents()
        let jpegItem = NSPasteboardItem()
        XCTAssertTrue(jpegItem.setData(jpegData, forType: NSPasteboard.PasteboardType("public.jpeg")))
        XCTAssertTrue(pb.writeObjects([jpegItem]))

        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        canvas.pasteFromPasteboard(pasteboard: pb)

        let cell1ImgIdx = try XCTUnwrap(doc.doc.cell(at: [1])?.image)
        XCTAssertGreaterThanOrEqual(cell1ImgIdx, 0, "Standalone MetalCanvasView must accept `public.jpeg` (`macos.mm:9`)")
        let pastedJPEG = doc.doc.images[cell1ImgIdx]
        XCTAssertEqual(pastedJPEG.format, .jpeg)
        let (jpgW, jpgH) = TreeSheetsPictures.pixels(pastedJPEG)
        XCTAssertEqual(jpgW, 120)
        XCTAssertEqual(jpgH, 80)

        // 3. TIFF-only fallback with 2x Retina DPI metadata (`macos.mm:9, 15-29`)
        let tiffRep = try makeBitmapRep(pixelWidth: 160, pixelHeight: 80, pointWidth: 80, pointHeight: 40)
        let tiffImage = NSImage(size: NSSize(width: 80, height: 40))
        tiffImage.addRepresentation(tiffRep)
        let tiffOnlyData = try XCTUnwrap(tiffImage.tiffRepresentation)
        pb.clearContents()
        let tiffItem = NSPasteboardItem()
        XCTAssertTrue(tiffItem.setData(tiffOnlyData, forType: .tiff))
        XCTAssertTrue(pb.writeObjects([tiffItem]))

        doc.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        canvas.pasteFromPasteboard(pasteboard: pb)

        let cell2ImgIdx = try XCTUnwrap(doc.doc.cell(at: [2])?.image)
        XCTAssertGreaterThanOrEqual(cell2ImgIdx, 0)
        let pastedTIFF = doc.doc.images[cell2ImgIdx]
        XCTAssertEqual(pastedTIFF.format, .png)
        XCTAssertEqual(pastedTIFF.scale, 2.0, accuracy: 0.01)
    }
}
