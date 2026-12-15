import AppKit
import XCTest
import TreeSheetsCore
import TreeSheetsMetal

/// Wave 22 standalone `MetalCanvasView` regression tests covering:
/// 1. Inline rich substring Copy/Cut/Paste (`CopyTextRange` + `OverlayRuns`), `plainTextOnly` (`PASTETEXT`),
///    and 1-for-1 `Text::FilterControls`.
/// 2. `CanvasHostConfiguration.defaultJPEG` encoding clipboard PNG/TIFF bitmaps as JPEG (`'J'`)
///    while preserving Retina `scaleFactor`.
@MainActor
final class Wave22StandaloneCanvasClipboardAndDefaultJPEGTests: XCTestCase {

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
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 0, width: pointWidth, height: pointHeight).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    func testStandaloneCanvasInlineRichCopyCutPasteAndPlainTextPaste() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        var src = Cell(text: "Hi😀BoldLink!")
        TreeSheetsRichText.formatRange(&src, start: 3, end: 7) { run in
            run.style = TextStyleFlags.bold.rawValue
            run.color = 0x11aa22
        }
        TreeSheetsRichText.setLink(&src, start: 7, end: 11, target: "https://example.com", internalLink: false)
        sheet.root.grid!.cells[0] = src
        sheet.root.grid!.cells[1].text = "Dst:"
        sheet.root.grid!.cells[2].text = "Plain:"

        let doc = SheetDocument(doc: sheet)
        let canvas = MetalCanvasView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), document: doc)

        // Inline copy "😀BoldLink" (UTF-16 2..<12)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.begin(.start)
        doc.editing?.caret = Caret(start: 2, end: 12, backward: false)
        canvas.copyToPasteboard(mode: .normal, pasteboard: pb)
        XCTAssertEqual(pb.string(forType: .string), "😀BoldLink")
        XCTAssertNotNil(pb.data(forType: MetalCanvasView.structuredPasteboardType))

        // Paste into inline editor of cell [1] -> retains bold+color & hyperlink!
        doc.finish()
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        doc.begin(.end)
        canvas.pasteFromPasteboard(pasteboard: pb)
        let dst1 = try XCTUnwrap(doc.doc.cell(at: [1]))
        XCTAssertEqual(dst1.text, "Dst:😀BoldLink")
        XCTAssertEqual(dst1.runs, [TextRun(start: 5, length: 4, style: TextStyleFlags.bold.rawValue, color: 0x11aa22)])
        XCTAssertEqual(dst1.links, [TextLink(start: 9, length: 4, internalLink: false, target: "https://example.com")])

        // Paste with `plainTextOnly: true` (`PASTETEXT`) into inline editor of cell [2] -> strips runs & links!
        doc.finish()
        doc.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        doc.begin(.end)
        canvas.pasteFromPasteboard(plainTextOnly: true, pasteboard: pb)
        let dst2 = try XCTUnwrap(doc.doc.cell(at: [2]))
        XCTAssertEqual(dst2.text, "Plain:😀BoldLink")
        XCTAssertTrue(dst2.runs.isEmpty)
        XCTAssertTrue(dst2.links.isEmpty)

        // Control chars pasted into inline editor map 1-for-1 to spaces (`Text::FilterControls`)
        pb.clearContents()
        pb.setString("1\r\n2\t3\u{0007}4", forType: .string)
        canvas.pasteFromPasteboard(pasteboard: pb)
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "Plain:😀BoldLink1  2 3 4")
    }

    func testStandaloneCanvasDefaultJPEGEncodesRetinaClipboardBitmapAsJPEG() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: doc,
            configuration: CanvasHostConfiguration(defaultJPEG: true)
        )

        // 2x Retina PNG on clipboard -> converted to JPEG ('J') with scale == 2.0 when `defaultJPEG == true`
        let retinaRep = try makeBitmapRep(pixelWidth: 160, pixelHeight: 80, pointWidth: 80, pointHeight: 40)
        let pngData = try XCTUnwrap(retinaRep.representation(using: .png, properties: [:]))
        let retinaImage = NSImage(size: NSSize(width: 80, height: 40))
        retinaImage.addRepresentation(retinaRep)

        pb.clearContents()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(pngData, forType: .png))
        if let tiffData = retinaImage.tiffRepresentation {
            _ = item.setData(tiffData, forType: .tiff)
        }
        XCTAssertTrue(pb.writeObjects([item]))

        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        canvas.pasteFromPasteboard(pasteboard: pb)

        let img0Idx = try XCTUnwrap(doc.doc.cell(at: [0])?.image)
        XCTAssertGreaterThanOrEqual(img0Idx, 0)
        let pic0 = doc.doc.images[img0Idx]
        XCTAssertEqual(pic0.format, .jpeg, "defaultJPEG == true must encode clipboard PNG bitmap as JPEG ('J')")
        XCTAssertEqual(pic0.scale, 2.0, accuracy: 0.01)
        XCTAssertEqual(pic0.bytes.prefix(2), Data([0xff, 0xd8]))

        // TIFF-only clipboard bitmap with `defaultJPEG == true` -> JPEG ('J') with scale == 2.0
        let tiffOnly = try XCTUnwrap(retinaImage.tiffRepresentation)
        pb.clearContents()
        let tiffItem = NSPasteboardItem()
        XCTAssertTrue(tiffItem.setData(tiffOnly, forType: .tiff))
        XCTAssertTrue(pb.writeObjects([tiffItem]))

        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        canvas.pasteFromPasteboard(pasteboard: pb)

        let img1Idx = try XCTUnwrap(doc.doc.cell(at: [1])?.image)
        XCTAssertGreaterThanOrEqual(img1Idx, 0)
        let pic1 = doc.doc.images[img1Idx]
        XCTAssertEqual(pic1.format, .jpeg, "defaultJPEG == true must encode clipboard TIFF bitmap as JPEG ('J')")
        XCTAssertEqual(pic1.scale, 2.0, accuracy: 0.01)
    }
}
