import CoreGraphics
import Foundation
import Metal
import PDFKit
import XCTest
import TreeSheetsCore
import TreeSheetsMetal

/// Wave 29 Metal GPU pixel + Vector PDF verification for customizable `Options > Colors…` colors
/// (`upstream/src/system.h:104-114`, `cell.h:163-169`, `text.h:400, 929, 944`, `grid.h:620`, `document.h:1742`).
final class Wave29MetalColorsAndPDFTests: XCTestCase {

    private struct RGBA8 {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    private struct PixelBuffer {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(cgImage: CGImage) {
            self.width = cgImage.width
            self.height = cgImage.height
            var data = [UInt8](repeating: 0, count: width * height * 4)
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(
                data: &data,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            self.bytes = data
        }

        func pixel(x: Int, y: Int) -> RGBA8 {
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, y))
            let i = (cy * width + cx) * 4
            return RGBA8(r: bytes[i], g: bytes[i + 1], b: bytes[i + 2], a: bytes[i + 3])
        }

        func pixels(inDocRect rect: CGRect, scale: CGFloat) -> [RGBA8] {
            let minX = max(0, Int(floor(rect.minX * scale)))
            let maxX = min(width - 1, Int(ceil(rect.maxX * scale)))
            let minY = max(0, Int(floor(rect.minY * scale)))
            let maxY = min(height - 1, Int(ceil(rect.maxY * scale)))
            guard minX <= maxX, minY <= maxY else { return [] }
            var out: [RGBA8] = []
            for y in minY...maxY {
                for x in minX...maxX {
                    out.append(pixel(x: x, y: y))
                }
            }
            return out
        }
    }

    func testWave29CustomColorsRenderInMetalAndVectorPDF() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU device available")
        }
        let renderer = try TreeSheetsMetalRenderer(device: device)

        // Build a 4x2 grid exercising all 8 rendering colors in ViewOptions
        var sheet = Sheet.makeEmpty(cols: 4, rows: 2)
        sheet.root.modifyCell(at: [0]) { c in c.text = "+"; c.type = 1 }                    // operationColor
        sheet.root.modifyCell(at: [1]) { c in c.text = "x"; c.type = 2 }                    // varAssignColor
        sheet.root.modifyCell(at: [2]) { c in c.text = "v"; c.type = 3 }                    // viewColor
        sheet.root.modifyCell(at: [3]) { c in c.text = "r"; c.type = 4 }                    // varReadColor
        sheet.root.modifyCell(at: [4]) { c in c.text = "CaretCell" }                        // cursorColor (inline edit)
        sheet.root.modifyCell(at: [5]) { c in c.text = "HoverTarget"; c.background = 0xffffff } // hoverShadowColor
        sheet.root.modifyCell(at: [6]) { c in c.text = "☐ MatchMe" }                        // searchColor (text + checkbox)
        sheet.root.modifyCell(at: [7]) { c in
            c.text = "ClickLink"
            c.links = [TextLink(start: 0, length: 9, internalLink: false, target: "https://example.com")]
        }

        // Distinct vivid native 0xBBGGRR colors (different from all C++ defaults!)
        let options = ViewOptions(
            search: "MatchMe",
            hoverShadow: true,
            cursorColor: 0xff00ff,      // Magenta (#ff00ff) instead of default green
            hoverShadowColor: 0xff0000, // Pure Blue (#0000ff) instead of default gray
            searchColor: 0x00cc00,      // Bright Green (#00cc00) instead of default red
            linkColor: 0x0088ff,        // Orange (#ff8800) instead of default blue
            operationColor: 0x20dd20,   // Green (#20dd20)
            varAssignColor: 0x20dddd,   // Yellow (#dddd20)
            varReadColor: 0xdd20dd,     // Magenta (#dd20dd)
            viewColor: 0xdddd20         // Cyan (#20dddd)
        )

        let layoutRoot = TreeSheetsLayout.layout(sheet: sheet, options: options)
        let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)
        let viewportSize = CGSize(width: ceil(docSize.width) + 40.0, height: ceil(docSize.height) + 40.0)
        let scale: CGFloat = 2.0

        let scene = CanvasRenderScene(
            sheet: sheet,
            layoutRoot: layoutRoot,
            options: options,
            viewportSize: viewportSize,
            contentsScale: scale,
            camera: CanvasCamera(panX: 0, panY: 0, zoom: 1.0),
            hoveredPath: [5],
            inlineEdit: InlineEditRenderState(
                cellPath: [4],
                scalarStart: 5,
                scalarEnd: 5,
                caretVisible: true
            )
        )

        let cgImage = try renderer.renderOffscreen(scene: scene)
        let buffer = PixelBuffer(cgImage: cgImage)

        // 1. Verify semantic Program cell backgrounds (operationColor, varAssignColor, viewColor, varReadColor)
        let scaleD = Double(scale)
        func assertCellCornerColor(path: CellPath, expectedNative: UInt32, label: String) throws {
            let box = try XCTUnwrap(TreeSheetsLayout.box(for: path, in: layoutRoot))
            let pxX = Int((box.x + box.w - 3.0) * scaleD)
            let pxY = Int((box.y + box.h - 3.0) * scaleD)
            let px = buffer.pixel(x: pxX, y: pxY)
            let (er, eg, eb) = TreeSheetsColor.components(expectedNative)
            XCTAssertEqual(Int(px.r), Int(er), accuracy: 6, "\(label) R mismatch")
            XCTAssertEqual(Int(px.g), Int(eg), accuracy: 6, "\(label) G mismatch")
            XCTAssertEqual(Int(px.b), Int(eb), accuracy: 6, "\(label) B mismatch")
        }

        try assertCellCornerColor(path: [0], expectedNative: options.operationColor, label: "operationColor")
        try assertCellCornerColor(path: [1], expectedNative: options.varAssignColor, label: "varAssignColor")
        try assertCellCornerColor(path: [2], expectedNative: options.viewColor, label: "viewColor")
        try assertCellCornerColor(path: [3], expectedNative: options.varReadColor, label: "varReadColor")

        // 2. Verify custom magenta `cursorColor` (#ff00ff) on inline caret beam in cell [4]
        let box4 = try XCTUnwrap(TreeSheetsLayout.box(for: [4], in: layoutRoot))
        let caretRect = TreeSheetsLayout.caretRect(in: box4, scalarIndex: 5, options: options)
        let caretPixels = buffer.pixels(inDocRect: caretRect.insetBy(dx: -1.0, dy: 0.0), scale: scale)
        XCTAssertTrue(
            caretPixels.contains(where: { Int($0.r) > 180 && Int($0.b) > 180 && Int($0.g) < 90 }),
            "Expected magenta caret pixels matching custom options.cursorColor (0xff00ff)"
        )

        // 3. Verify custom blue `hoverShadowColor` (0xff0000 -> #0000ff at alpha 56/255 over white -> ~200, 200, 255)
        let box5 = try XCTUnwrap(TreeSheetsLayout.box(for: [5], in: layoutRoot))
        let hoverX = Int((box5.x + box5.w - 3.0) * scaleD)
        let hoverY = Int((box5.y + box5.h - 3.0) * scaleD)
        let hoverPx = buffer.pixel(x: hoverX, y: hoverY)
        XCTAssertGreaterThan(Int(hoverPx.b) - Int(hoverPx.r), 30, "Hovered cell must show blue tint from custom hoverShadowColor")
        XCTAssertGreaterThan(Int(hoverPx.b) - Int(hoverPx.g), 30, "Hovered cell must show blue tint from custom hoverShadowColor")

        // 4. Verify custom green `searchColor` (0x00cc00 -> #00cc00) on search-matched checkbox/text in cell [6]
        let box6 = try XCTUnwrap(TreeSheetsLayout.box(for: [6], in: layoutRoot))
        let matchPixels = buffer.pixels(
            inDocRect: CGRect(x: box6.x + 2.0, y: box6.y + 2.0, width: box6.w - 4.0, height: box6.h - 4.0),
            scale: scale
        )
        XCTAssertTrue(
            matchPixels.contains(where: { Int($0.g) > 150 && Int($0.r) < 80 && Int($0.b) < 80 }),
            "Expected green search-match pixels from custom options.searchColor (0x00cc00)"
        )

        // 5. Verify custom orange `linkColor` (0x0088ff -> #ff8800) on hyperlink in cell [7]
        let box7 = try XCTUnwrap(TreeSheetsLayout.box(for: [7], in: layoutRoot))
        let linkPixels = buffer.pixels(
            inDocRect: CGRect(x: box7.x + 2.0, y: box7.y + 2.0, width: box7.w - 4.0, height: box7.h - 4.0),
            scale: scale
        )
        let hasOrangeLink = linkPixels.contains { px in
            let r = Int(px.r)
            let g = Int(px.g)
            let b = Int(px.b)
            return r > 180 && g > 80 && g < 180 && b < 70
        }
        XCTAssertTrue(
            hasOrangeLink,
            "Expected orange link pixels from custom options.linkColor (0x0088ff)"
        )

        // 6. Verify Vector PDF renders cleanly with custom colors (non-empty PDF + searchable text + link annotation)
        let pdfData = try TreeSheetsVectorPDFRenderer.renderPDF(
            sheet: sheet,
            options: options,
            settings: nil
        )
        let pdfDoc = try XCTUnwrap(PDFDocument(data: pdfData))
        XCTAssertEqual(pdfDoc.pageCount, 1)
        let page = try XCTUnwrap(pdfDoc.page(at: 0))
        XCTAssertTrue((page.string ?? "").contains("ClickLink"))
        XCTAssertTrue((page.string ?? "").contains("MatchMe"))
        XCTAssertTrue(page.annotations.contains(where: { $0.url?.absoluteString == "https://example.com" }))
    }
}
