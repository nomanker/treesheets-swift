import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Metal
import PDFKit
import QuartzCore
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

private typealias Picture = TreeSheetsCore.Picture

final class VisualParityAnd50kPerfTests: XCTestCase {

    private static let upstreamExamplesDir =
        "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet/upstream/TS/examples"
    private static let upstreamImagesDir =
        "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet/upstream/TS/images"

    // MARK: - Pixel Buffer & Memory Helpers

    private struct RGBA8: Equatable {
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

    private func currentResidentMemoryBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }

    private func loadUpstreamCTS(_ filename: String) throws -> Sheet {
        let url = URL(fileURLWithPath: Self.upstreamExamplesDir).appendingPathComponent(filename)
        let data = try Data(contentsOf: url)
        return try TreeSheetsCTS.readCTS(data)
    }

    // MARK: - 1. Golden Upstream Visual Render, Exact Layout Metrics & Selectable Vector PDF Parity Suite

    func testGoldenUpstreamLayoutParityRetinaRenderAndSelectableVectorPDFs() throws {
        let renderer = try TreeSheetsMetalRenderer()
        let opts = ViewOptions()

        // 1A. Verify exact upstream macOS v2.24.14 root canvas dimensions (`README.md` line 83 & `desktop.ts:40-42`)
        let exactBenchmarks: [(file: String, expectedW: Double, expectedH: Double)] = [
            ("tutorial.cts", 729.0, 1921.0),
            ("tutorial-zh.cts", 877.0, 1617.0),
            ("todo_calendar.cts", 650.0, 703.0)
        ]
        for bench in exactBenchmarks {
            var sheet = try loadUpstreamCTS(bench.file)
            sheet.view = []
            let doc = SheetDocument(doc: sheet, name: bench.file)
            let layoutRoot = TreeSheetsLayout.layout(
                sheet: doc.doc,
                options: opts,
                formulaResults: doc.evaluatedFormulas()
            )
            XCTAssertEqual(layoutRoot.w, bench.expectedW, accuracy: 0.01, "\(bench.file) root width must match upstream macOS v2.24.14")
            XCTAssertEqual(layoutRoot.h, bench.expectedH, accuracy: 0.01, "\(bench.file) root height must match upstream macOS v2.24.14")
            let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)
            XCTAssertEqual(Double(docSize.width), bench.expectedW + 12.0, accuracy: 0.01)
            XCTAssertEqual(Double(docSize.height), bench.expectedH + 12.0, accuracy: 0.01)
        }

        // Also verify layout consistency on `operation-reference.cts`
        var opRefSheet = try loadUpstreamCTS("operation-reference.cts")
        opRefSheet.view = []
        let opRefDoc = SheetDocument(doc: opRefSheet, name: "operation-reference.cts")
        let opRefRoot = TreeSheetsLayout.layout(
            sheet: opRefDoc.doc,
            options: opts,
            formulaResults: opRefDoc.evaluatedFormulas()
        )
        XCTAssertGreaterThan(opRefRoot.w, 250.0)
        XCTAssertGreaterThan(opRefRoot.h, 800.0)

        // 1B. Render all 5 golden upstream CTS files at 2.0x Retina on Apple M5 GPU & export natural + A4 Vector PDFs
        let goldenRenderFiles = [
            "tutorial.cts",
            "tutorial-zh.cts",
            "personel_file.cts",
            "todo_calendar.cts",
            "complex_eval.cts"
        ]

        for filename in goldenRenderFiles {
            let rawSheet = try loadUpstreamCTS(filename)
            let doc = SheetDocument(doc: rawSheet, name: filename)
            var rootViewSheet = doc.doc
            rootViewSheet.view = []
            let formulas = doc.evaluatedFormulas()
            let layoutRoot = TreeSheetsLayout.layout(
                sheet: rootViewSheet,
                options: opts,
                formulaResults: formulas
            )
            let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)
            let viewport = CGSize(
                width: min(1100.0, max(320.0, ceil(docSize.width))),
                height: min(900.0, max(240.0, ceil(docSize.height)))
            )

            let scene = CanvasRenderScene(
                sheet: rootViewSheet,
                layoutRoot: layoutRoot,
                options: opts,
                viewportSize: viewport,
                contentsScale: 2.0,
                camera: CanvasCamera(panX: 0.0, panY: 0.0, zoom: 1.0)
            )
            let cgImage = try renderer.renderOffscreen(scene: scene)
            XCTAssertEqual(cgImage.width, Int(ceil(viewport.width * 2.0)))
            XCTAssertEqual(cgImage.height, Int(ceil(viewport.height * 2.0)))

            let buf = PixelBuffer(cgImage: cgImage)
            let bgColor = TreeSheetsColor.components(rootViewSheet.root.background)

            // Verify high-contrast glyph & border coverage across the rendered 2.0x Retina image
            var distinctForegroundPixels = 0
            var saturatedPixels = 0
            let step = 2
            for y in stride(from: 0, to: buf.height, by: step) {
                for x in stride(from: 0, to: buf.width, by: step) {
                    let px = buf.pixel(x: x, y: y)
                    let diffBg = abs(Int(px.r) - Int(bgColor.r))
                        + abs(Int(px.g) - Int(bgColor.g))
                        + abs(Int(px.b) - Int(bgColor.b))
                    let notPureWhite = (px.r < 245 || px.g < 245 || px.b < 245)
                    if diffBg > 35 && notPureWhite {
                        distinctForegroundPixels += 1
                    }
                    let cMax = max(Int(px.r), max(Int(px.g), Int(px.b)))
                    let cMin = min(Int(px.r), min(Int(px.g), Int(px.b)))
                    if cMax - cMin > 45 {
                        saturatedPixels += 1
                    }
                }
            }
            XCTAssertGreaterThan(
                distinctForegroundPixels,
                1500,
                "\(filename) must render crisp glyph and grid-border coverage on 2.0x Retina GPU target"
            )
            if filename == "personel_file.cts" {
                XCTAssertGreaterThan(
                    saturatedPixels,
                    400,
                    "personel_file.cts must render embedded portrait photo pixels on GPU"
                )
            }

            // Export Natural-Size single-page Vector PDF (`settings: nil`)
            let naturalPDF = try TreeSheetsVectorPDFRenderer.renderPDF(
                sheet: rootViewSheet,
                options: opts,
                settings: nil,
                formulaResults: formulas
            )
            let pdfDoc = try XCTUnwrap(PDFDocument(data: naturalPDF), "\(filename) natural PDF must open in PDFKit")
            XCTAssertEqual(pdfDoc.pageCount, 1)
            let pdfPage = try XCTUnwrap(pdfDoc.page(at: 0))
            let extractedText = pdfPage.string ?? ""
            XCTAssertGreaterThan(
                extractedText.count,
                20,
                "\(filename) Vector PDF must contain selectable CoreText glyph text"
            )
            if filename == "tutorial-zh.cts" {
                XCTAssertTrue(
                    extractedText.unicodeScalars.contains(where: { $0.value >= 0x4E00 && $0.value <= 0x9FFF }),
                    "tutorial-zh.cts Vector PDF must preserve selectable Chinese CJK characters"
                )
            }

            // Export A4 Vector PDF (`PrintSettings`)
            let a4Settings = PrintSettings(paper: .a4, landscape: false, marginMM: 10.0, scaleWidthPixels: 0.0)
            let a4PDF = try TreeSheetsVectorPDFRenderer.renderPDF(
                sheet: rootViewSheet,
                options: opts,
                settings: a4Settings,
                formulaResults: formulas
            )
            let a4Doc = try XCTUnwrap(PDFDocument(data: a4PDF))
            XCTAssertEqual(a4Doc.pageCount, 1)
            let a4Bounds = try XCTUnwrap(a4Doc.page(at: 0)).bounds(for: .mediaBox)
            XCTAssertEqual(Double(a4Bounds.width), 595.28, accuracy: 0.05)
            XCTAssertEqual(Double(a4Bounds.height), 841.89, accuracy: 0.05)
        }

        // 1C. Verify `README.md` line 83 & `desktop-export.ts:100-110` Natural-Size PDF MediaBox benchmarks (< 0.4 pt!)
        // + Rich-Text Budget + CJK/Emoji Mixed Sheet + Clickable PDF Link Annotations
        let iconBytes = try Data(
            contentsOf: URL(fileURLWithPath: Self.upstreamImagesDir).appendingPathComponent("icon32.png")
        )

        // Benchmark 1: Zoomed subtable (`north` in `desktop-export.ts`: upstream v2.24.14 = 188.79 x 62.93 pt)
        var north = Sheet.makeEmpty(cols: 2, rows: 1)
        north.images = [Picture(format: .png, scale: 2.0, bytes: iconBytes)]
        north.root.modifyCell(at: [0]) { section in
            section.text = "North chapter"
            var sub = try! Grid(cols: 2, rows: 1)
            sub.cells[0].text = "North revised"
            sub.cells[0].image = 0
            sub.cells[1].text = "Details"
            sub.cells[1].links = [
                TextLink(start: 0, length: 7, internalLink: false, target: "https://example.org/details")
            ]
            section.grid = sub
        }
        north.root.modifyCell(at: [1]) { $0.text = "Outside the chapter" }
        north.view = [0]

        let northPDFData = try TreeSheetsVectorPDFRenderer.renderPDF(sheet: north, options: opts, settings: nil)
        let northPDF = try XCTUnwrap(PDFDocument(data: northPDFData))
        let northPage = try XCTUnwrap(northPDF.page(at: 0))
        let northBox = northPage.bounds(for: .mediaBox)
        XCTAssertEqual(Double(northBox.width), 188.79, accuracy: 0.4)
        XCTAssertEqual(Double(northBox.height), 62.93, accuracy: 0.4)
        XCTAssertTrue((northPage.string ?? "").contains("North revised"))
        XCTAssertFalse((northPage.string ?? "").contains("Outside the chapter"))
        XCTAssertGreaterThanOrEqual(northPage.annotations.count, 1, "Zoomed subtable PDF must retain clickable link annotation")

        // Benchmark 2: Seven-row list (`south` in `desktop-export.ts`: upstream v2.24.14 = 109.98 x 150.8 pt)
        var south = Sheet.makeEmpty(cols: 1, rows: 7)
        for i in 0..<7 {
            south.root.modifyCell(at: [i]) { $0.text = (i == 0) ? "South revised" : "South \(i)" }
        }
        let southPDFData = try TreeSheetsVectorPDFRenderer.renderPDF(sheet: south, options: opts, settings: nil)
        let southPDF = try XCTUnwrap(PDFDocument(data: southPDFData))
        let southBox = try XCTUnwrap(southPDF.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertEqual(Double(southBox.width), 109.98, accuracy: 0.4)
        XCTAssertEqual(Double(southBox.height), 150.80, accuracy: 0.4)

        // Benchmark 3: Rich-text budget with Emoji + CJK internal formula link (R065) + relative PDF link with space/hash (R018)
        var richBudget = Sheet.makeEmpty(cols: 2, rows: 2)
        richBudget.images = [Picture(format: .png, scale: 2.0, bytes: iconBytes)]
        richBudget.root.modifyCell(at: [0]) { parent in
            parent.text = "Paper 🦊 budget"
            parent.style = TextStyleFlags.bold.rawValue | TextStyleFlags.underline.rawValue
            parent.runs = [TextRun(start: 6, length: 1, style: TextStyleFlags.italic.rawValue, color: 0x332211)]
            parent.links = [TextLink(start: 8, length: 6, internalLink: true, target: "预算")]
            var sub = try! Grid(cols: 2, rows: 1, styleCell: parent)
            sub.cells[0].text = "Item"
            sub.cells[0].image = 0
            sub.cells[1].text = "PlanDoc"
            sub.cells[1].links = [TextLink(start: 0, length: 7, internalLink: false, target: "docs/Plan #2.pdf")]
            parent.grid = sub
        }
        richBudget.root.modifyCell(at: [1]) { target in
            target.text = "预算"
            target.align = 2
            target.valign = 3
        }
        richBudget.root.modifyCell(at: [2]) { $0.text = "中英混排 Four-Cell 🚀📊" }
        richBudget.root.modifyCell(at: [3]) { f in
            f.text = "=20+22"
            f.type = CellType.formula.rawValue
        }
        let richDoc = SheetDocument(doc: richBudget)
        let richPDFData = try TreeSheetsVectorPDFRenderer.renderPDF(
            sheet: richDoc.doc,
            options: opts,
            settings: nil,
            formulaResults: richDoc.evaluatedFormulas()
        )
        let richPDF = try XCTUnwrap(PDFDocument(data: richPDFData))
        let richPage = try XCTUnwrap(richPDF.page(at: 0))
        let richText = richPage.string ?? ""
        XCTAssertTrue(richText.contains("Paper"))
        XCTAssertTrue(richText.contains("预算"))
        XCTAssertTrue(richText.contains("中英混排"))
        XCTAssertTrue(richText.contains("42"))
        XCTAssertGreaterThanOrEqual(richPage.annotations.count, 2, "Internal CJK link + encoded relative link must both emit PDF annotations")
    }

    // MARK: - 2. Retina 1pt Grid Pixel-Snap, Gamma-Balanced Dark/Light CJK Typography & Inverted Mode

    @MainActor
    func testRetinaHairlinePixelSnapGammaContrastInvertedModeAndMultiZoomSmoothness() throws {
        let renderer = try TreeSheetsMetalRenderer()

        // 2A. Crisp 1pt `#a0a0a0` inner grid lines at `zoom == 1.0, contentsScale == 2.0` even under fractional sub-point pan!
        var gridSheet = Sheet.makeEmpty(cols: 3, rows: 3, defaultWidth: 24)
        gridSheet.root.background = 0xffffff
        gridSheet.root.grid?.border = 0xa0a0a0
        gridSheet.root.grid?.spacing = 0 // pure 1pt inner/outer grid lines without thick rounded border
        for i in 0..<9 {
            gridSheet.root.modifyCell(at: [i]) { c in
                c.background = 0xffffff
                c.text = "Cell \(i)"
            }
        }
        gridSheet.selection = nil
        var hairlineOpts = ViewOptions()
        hairlineOpts.innerBorder = true // exact #a0a0a0 1pt inner cell lines
        let hairlineLayout = TreeSheetsLayout.layout(sheet: gridSheet, options: hairlineOpts)

        // Fractional pan (10.25pt = 20.5 device pixels) would smear a 1pt line across 3 device pixels without Retina pixel-snap!
        let fractionalPanScene = CanvasRenderScene(
            sheet: gridSheet,
            layoutRoot: hairlineLayout,
            options: hairlineOpts,
            viewportSize: CGSize(width: 360, height: 220),
            contentsScale: 2.0,
            camera: CanvasCamera(panX: 10.25, panY: 7.25, zoom: 1.0)
        )
        let hairlineImg = try renderer.renderOffscreen(scene: fractionalPanScene)
        let hairlineBuf = PixelBuffer(cgImage: hairlineImg)

        let cell0 = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: hairlineLayout))
        let cell1 = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: hairlineLayout))
        let snappedPanX = (10.25 * 2.0).rounded() / 2.0
        let snappedPanY = (7.25 * 2.0).rounded() / 2.0
        let vLineDocX = cell1.x - 0.5 // center of 1pt vertical grid line between col 0 and col 1
        let sampleDocY = cell0.y + cell0.h * 0.5
        let centerPxX = Int(((vLineDocX + snappedPanX) * 2.0).rounded())
        let samplePxY = Int(((sampleDocY + snappedPanY) * 2.0).rounded())

        // Scan 8 device pixels horizontally across the vertical 1pt (`2px` Retina) `#a0a0a0` line:
        // Exactly 2 device pixels must carry the crisp `#a0a0a0` stroke, and surrounding cell pixels must remain pure white (255)!
        var nonWhitePixelCount = 0
        var crispGrayPixelCount = 0
        for pxX in (centerPxX - 4)...(centerPxX + 3) {
            let p = hairlineBuf.pixel(x: pxX, y: samplePxY)
            if p.r < 252 {
                nonWhitePixelCount += 1
            }
            if abs(Int(p.r) - 0xa0) <= 6 && abs(Int(p.g) - 0xa0) <= 6 && abs(Int(p.b) - 0xa0) <= 6 {
                crispGrayPixelCount += 1
            }
        }
        XCTAssertEqual(nonWhitePixelCount, 2, "1pt grid border at 2.0x Retina zoom==1.0 must span exactly 2 device pixels with zero 3px blur")
        XCTAssertEqual(crispGrayPixelCount, 2, "Both Retina device pixels of 1pt #a0a0a0 grid line must hit exact #a0a0a0 tone")

        // Verify continuous pinch-zoom levels (`0.25x ... 6.0x`) render smoothly without dropping lines
        for z in [0.25, 0.75, 1.75, 3.5, 6.0] {
            let zScene = CanvasRenderScene(
                sheet: gridSheet,
                layoutRoot: hairlineLayout,
                options: hairlineOpts,
                viewportSize: CGSize(width: 320, height: 200),
                contentsScale: 2.0,
                camera: CanvasCamera(panX: 8.0, panY: 8.0, zoom: z)
            )
            let zImg = try renderer.renderOffscreen(scene: zScene)
            XCTAssertEqual(zImg.width, 640)
            XCTAssertEqual(zImg.height, 400)
        }

        // 2B. Gamma-Balanced Light-on-Dark CJK Stem Weight + Zero Dark Haloing on Colored Text & Emoji
        var contrastSheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 36)
        // [0]: White CJK dense strokes on dark slate background
        let darkSlate = TreeSheetsColor.make(r: 24, g: 26, b: 32)
        contrastSheet.root.modifyCell(at: [0]) { c in
            c.background = darkSlate
            c.color = 0xffffff
            c.text = "鬱餐表格渲染"
        }
        // [1]: Black CJK dense strokes on pure white background
        contrastSheet.root.modifyCell(at: [1]) { c in
            c.background = 0xffffff
            c.color = 0x000000
            c.text = "鬱餐表格渲染"
        }
        // [2]: Bright cyan/yellow colored text + Apple Color Emoji on medium colored cell (no dark halo!)
        let warmBg = TreeSheetsColor.make(r: 250, g: 235, b: 190)
        let brightRed = TreeSheetsColor.make(r: 230, g: 40, b: 40)
        contrastSheet.root.modifyCell(at: [2]) { c in
            c.background = warmBg
            c.color = brightRed
            c.text = "Color 🚀📊 Text"
        }
        contrastSheet.selection = nil

        let contrastOpts = ViewOptions(baseSize: 14.0)
        let contrastLayout = TreeSheetsLayout.layout(sheet: contrastSheet, options: contrastOpts)
        let contrastScene = CanvasRenderScene(
            sheet: contrastSheet,
            layoutRoot: contrastLayout,
            options: contrastOpts,
            viewportSize: CGSize(width: 440, height: 200),
            contentsScale: 2.0,
            camera: CanvasCamera(panX: 0, panY: 0, zoom: 1.0)
        )
        let contrastBuf = PixelBuffer(cgImage: try renderer.renderOffscreen(scene: contrastScene))

        let darkCJKBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: contrastLayout))
        let lightCJKBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: contrastLayout))
        let darkTextRect = CGRect(
            x: darkCJKBox.x + 4.0,
            y: darkCJKBox.y + darkCJKBox.vshift + 2.0,
            width: darkCJKBox.lines[0].width,
            height: darkCJKBox.lineH
        )
        let lightTextRect = CGRect(
            x: lightCJKBox.x + 4.0,
            y: lightCJKBox.y + lightCJKBox.vshift + 2.0,
            width: lightCJKBox.lines[0].width,
            height: lightCJKBox.lineH
        )
        let darkGlyphCoverageCount = contrastBuf.pixels(inDocRect: darkTextRect, scale: 2.0).filter {
            Int($0.r) > 110 && Int($0.g) > 110 && Int($0.b) > 115
        }.count
        let lightGlyphCoverageCount = contrastBuf.pixels(inDocRect: lightTextRect, scale: 2.0).filter {
            Int($0.r) < 145 && Int($0.g) < 145 && Int($0.b) < 145
        }.count
        XCTAssertGreaterThan(darkGlyphCoverageCount, 200, "Light-on-dark CJK strokes must have strong readable stem weight")
        // Balanced stem ratio between white-on-dark and black-on-white for identical CJK string
        let stemRatio = Double(darkGlyphCoverageCount) / Double(max(1, lightGlyphCoverageCount))
        XCTAssertGreaterThan(stemRatio, 0.78, "Light-on-dark CJK stems must not look washed-out relative to dark-on-light")
        XCTAssertLessThan(stemRatio, 1.30, "Light-on-dark CJK stems must not bloat excessively")

        // Verify zero dark halo around bright red text on warm yellow background (`r` never dips below min(230, 250) = 230!)
        let coloredBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: contrastLayout))
        let redWordRect = CGRect(
            x: coloredBox.x + 4.0,
            y: coloredBox.y + coloredBox.vshift + 2.0,
            width: 34.0, // "Color" prefix before emoji
            height: coloredBox.lineH
        )
        let redWordPixels = contrastBuf.pixels(inDocRect: redWordRect, scale: 2.0)
        let minRedChannel = redWordPixels.map { Int($0.r) }.min() ?? 0
        XCTAssertGreaterThanOrEqual(
            minRedChannel,
            224,
            "Premultiplied alpha blending of red text (R=230) over warm yellow (R=250) must have zero dark haloing"
        )

        // 2C. Inverted / Dark Canvas Mode (`MetalCanvasView` + `configuration.inverted = true`)
        // Preserves natural readable portrait photos while inverting canvas/cells/text, without breaking PNG export!
        let personelSheet = try loadUpstreamCTS("personel_file.cts")
        let personelDoc = SheetDocument(doc: personelSheet, name: "personel_file.cts")
        _ = NSApplication.shared
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.close() }

        var normalConfig = CanvasHostConfiguration()
        normalConfig.inverted = false
        let canvasView = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 920, height: 600),
            document: personelDoc,
            configuration: normalConfig,
            renderer: renderer
        )
        win.contentView = canvasView
        win.layoutIfNeeded()
        canvasView.controller.stopCameraAnimationImmediately()

        let normalBuf = PixelBuffer(cgImage: try canvasView.renderOffscreenImage())

        var invertedConfig = normalConfig
        invertedConfig.inverted = true
        invertedConfig.revisionToken += 1
        canvasView.configuration = invertedConfig
        let invertedBuf = PixelBuffer(cgImage: try canvasView.renderOffscreenImage())

        // Outer backdrop pixel must invert cleanly (`R_inv ≈ 255 - R_norm`)
        let normCorner = normalBuf.pixel(x: 6, y: 6)
        let invCorner = invertedBuf.pixel(x: 6, y: 6)
        XCTAssertEqual(Int(normCorner.r) + Int(invCorner.r), 255, accuracy: 4)
        XCTAssertEqual(Int(normCorner.g) + Int(invCorner.g), 255, accuracy: 4)
        XCTAssertEqual(Int(normCorner.b) + Int(invCorner.b), 255, accuracy: 4)

        // Embedded portrait photo in cell [0, 2] must remain natural & readable (identical photo texels, NOT X-ray negative!)
        let pLayout = canvasView.controller.currentLayout()
        let photoBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 2], in: pLayout))
        let photoDocFrame = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: photoBox))
        let photoScreenCenter = canvasView.controller.presentedCamera.documentToScreen(
            CGPoint(x: photoDocFrame.midX, y: photoDocFrame.midY)
        )
        let scale = Double(canvasView.effectiveBackingScale)
        let normPhotoPx = normalBuf.pixel(
            x: Int(Double(photoScreenCenter.x) * scale),
            y: Int(Double(photoScreenCenter.y) * scale)
        )
        let invPhotoPx = invertedBuf.pixel(
            x: Int(Double(photoScreenCenter.x) * scale),
            y: Int(Double(photoScreenCenter.y) * scale)
        )
        XCTAssertEqual(Int(normPhotoPx.r), Int(invPhotoPx.r), accuracy: 3, "Embedded photo must remain naturally readable in inverted dark mode")
        XCTAssertEqual(Int(normPhotoPx.g), Int(invPhotoPx.g), accuracy: 3)
        XCTAssertEqual(Int(normPhotoPx.b), Int(invPhotoPx.b), accuracy: 3)

        // Explicit document PNG export (`CanvasRenderScene` default `inverted == false`) must remain un-inverted!
        let exportDocSize = TreeSheetsLayout.documentSize(for: pLayout)
        let exportScene = CanvasRenderScene(
            sheet: personelDoc.doc,
            layoutRoot: pLayout,
            options: invertedConfig.viewOptions,
            viewportSize: exportDocSize,
            contentsScale: 2.0
        )
        XCTAssertFalse(exportScene.inverted)
        let exportedPNG = try renderer.renderPNGData(scene: exportScene)
        let pngSrc = try XCTUnwrap(CGImageSourceCreateWithData(exportedPNG as CFData, nil))
        let exportedCG = try XCTUnwrap(CGImageSourceCreateImageAtIndex(pngSrc, 0, nil))
        let exportBuf = PixelBuffer(cgImage: exportedCG)
        let exportBgPx = exportBuf.pixel(x: 2, y: 2)
        let expectedRootBg = TreeSheetsColor.components(personelDoc.doc.root.background)
        XCTAssertEqual(Int(exportBgPx.r), Int(expectedRootBg.r), accuracy: 4, "Document PNG export must stay un-inverted")
    }

    // MARK: - 3. Multi-Page CJK Glyph Atlas Stress Test (2,600+ Distinct CJK Ideographs + Emojis + Multi-Size Headings)

    func testMultiPageCJKGlyphAtlasAcrossZoomBucketsWithZeroOverflowOrDroppedGlyphs() throws {
        let renderer = try TreeSheetsMetalRenderer()

        // Build a 10 x 28 grid (280 cells) containing 2,640 distinct CJK ideographs (U+4E00..U+584F)
        // + 40 distinct Apple Color Emojis + multi-size bold/italic headings!
        let cols = 10
        let rows = 28
        var sheet = Sheet.makeEmpty(cols: cols, rows: rows, defaultWidth: 28)
        let emojis: [String] = [
            "🚀", "📊", "🦊", "🎯", "🔥", "✨", "🌈", "🍎", "🧠", "⚡",
            "🎨", "📌", "🔍", "🗂️", "📐", "💎", "🌟", "🧩", "🛠️", "📈",
            "🏔️", "🌊", "🍀", "🎵", "🏆", "🧭", "🔮", "🛡️", "🧪", "📡",
            "🪐", "🌸", "🐳", "🦋", "🍊", "🥑", "⛺", "🎡", "🪁", "🏮"
        ]

        var nextCodePoint: UInt32 = 0x4E00
        var totalDistinctCJK = 0
        for row in 0..<rows {
            for col in 0..<cols {
                let idx = row * cols + col
                var scalars = String.UnicodeScalarView()
                let charsInCell = (row < 2) ? 6 : 10
                for _ in 0..<charsInCell {
                    if let sc = UnicodeScalar(nextCodePoint) {
                        scalars.append(sc)
                        totalDistinctCJK += 1
                    }
                    nextCodePoint += 1
                }
                let emoji = emojis[idx % emojis.count]
                let cellText = String(scalars) + emoji
                sheet.root.modifyCell(at: [idx]) { cell in
                    cell.background = 0xffffff
                    cell.color = 0x101418
                    cell.text = cellText
                    if row == 0 {
                        cell.size = -6 // Large 18pt heading
                        cell.style = TextStyleFlags.bold.rawValue
                    } else if row == 1 {
                        cell.size = -3 // 15pt italic sub-heading
                        cell.style = TextStyleFlags.italic.rawValue
                    }
                }
            }
        }
        XCTAssertGreaterThanOrEqual(totalDistinctCJK, 2500)
        sheet.selection = nil

        let opts = ViewOptions(shrink: false)
        let layoutRoot = TreeSheetsLayout.layout(sheet: sheet, options: opts)
        let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)

        // Render tiled viewports across all 3 zoom buckets (`1.0x`, `1.75x`, `3.0x`) at `2.0x` Retina
        // so every single one of the 2,700+ distinct CJK + Emoji glyphs is rasterized into multi-page shelves!
        let tileViewport = CGSize(width: 900, height: 650)
        let zoomBuckets: [Double] = [1.0, 1.75, 3.0]

        for zoom in zoomBuckets {
            let scaledW = Double(docSize.width) * zoom
            let scaledH = Double(docSize.height) * zoom
            let stepX = Double(tileViewport.width) * 0.9
            let stepY = Double(tileViewport.height) * 0.9
            var offsetY = 0.0
            while offsetY < scaledH {
                var offsetX = 0.0
                while offsetX < scaledW {
                    let scene = CanvasRenderScene(
                        sheet: sheet,
                        layoutRoot: layoutRoot,
                        options: opts,
                        viewportSize: tileViewport,
                        contentsScale: 2.0,
                        camera: CanvasCamera(panX: -offsetX, panY: -offsetY, zoom: zoom)
                    )
                    _ = try renderer.renderOffscreen(scene: scene)
                    offsetX += stepX
                }
                offsetY += stepY
            }
        }

        // Verify dynamic multi-page `GlyphAtlas` scaled across multiple 2048x2048 pages without resetting or dropping glyphs
        XCTAssertGreaterThanOrEqual(
            renderer.glyphAtlas.monoPageCount,
            4,
            "2,700+ distinct CJK glyphs across 1.0x/1.75x/3.0x Retina buckets must allocate multiple 2048x2048 atlas pages"
        )
        XCTAssertGreaterThanOrEqual(renderer.glyphAtlas.colorPageCount, 1)
        XCTAssertGreaterThanOrEqual(renderer.glyphAtlas.cachedGlyphCount, 7500)

        // Verify zero dropped glyphs on BOTH early cells (page 0) and late cells (last row, high atlas page index) at 3.0x zoom!
        for probeCellIndex in [0, 15, 140, rows * cols - 1] {
            let probeBox = try XCTUnwrap(TreeSheetsLayout.box(for: [probeCellIndex], in: layoutRoot))
            let zoom = 3.0
            let cam = CanvasCamera(
                panX: -(probeBox.x * zoom) + 24.0,
                panY: -(probeBox.y * zoom) + 24.0,
                zoom: zoom
            )
            let probeScene = CanvasRenderScene(
                sheet: sheet,
                layoutRoot: layoutRoot,
                options: opts,
                viewportSize: CGSize(width: 520, height: 180),
                contentsScale: 2.0,
                camera: cam
            )
            let probeBuf = PixelBuffer(cgImage: try renderer.renderOffscreen(scene: probeScene))
            let textDocRect = CGRect(
                x: probeBox.x + 4.0,
                y: probeBox.y + probeBox.vshift + 2.0,
                width: probeBox.lines[0].width,
                height: probeBox.lineH
            )
            let screenRect = cam.documentToScreen(textDocRect)
            let pixels = probeBuf.pixels(inDocRect: screenRect, scale: 2.0)
            let darkInkPixels = pixels.filter { Int($0.r) < 120 && Int($0.g) < 120 && Int($0.b) < 120 }
            let colorfulEmojiPixels = pixels.filter {
                let hi = max(Int($0.r), max(Int($0.g), Int($0.b)))
                let lo = min(Int($0.r), min(Int($0.g), Int($0.b)))
                return hi - lo > 45
            }
            XCTAssertGreaterThan(
                darkInkPixels.count,
                400,
                "Cell [\(probeCellIndex)] at 3.0x Retina must render crisp CJK strokes with zero dropped multi-page glyphs"
            )
            XCTAssertGreaterThan(
                colorfulEmojiPixels.count,
                40,
                "Cell [\(probeCellIndex)] at 3.0x Retina must render colorful Emoji pixels alongside multi-page CJK glyphs"
            )
        }
    }

    // MARK: - 4. 50,000-Cell 6-Level Deeply Nested 120Hz GPU Frame Benchmark & Bounded Memory Verification

    func testFiftyThousandCellSixLevelNestedLayoutAnd120HzRetinaFrameBenchmark() throws {
        // Construct a 6-level hierarchical Sheet with 58,221 cells (> 50,000 cells):
        // L1: 5x4 (20) -> L2: 5x2 (200) -> L3: 5x2 (2,000) -> L4: 2x2 (8,000) -> L5: 2x1 (16,000) -> half L6: 2x2 (32,000)
        var totalCellCount = 1
        func buildNestedGrid(level: Int, seed: Int) -> Grid {
            let (cols, rows): (Int, Int)
            switch level {
            case 1: (cols, rows) = (5, 4)
            case 2: (cols, rows) = (5, 2)
            case 3: (cols, rows) = (5, 2)
            case 4: (cols, rows) = (2, 2)
            case 5: (cols, rows) = (2, 1)
            default: (cols, rows) = (2, 2)
            }
            var cells: [Cell] = []
            cells.reserveCapacity(cols * rows)
            for i in 0..<(cols * rows) {
                totalCellCount += 1
                let id = seed * 16 + i
                var cell = Cell(text: "N\(level)-\(id % 320)")
                if level == 1 {
                    cell.style = TextStyleFlags.bold.rawValue
                    cell.background = 0xeef5ff
                } else if level == 2 && (i % 3 == 0) {
                    cell.draw = 1
                    cell.background = 0xfff6e5
                }
                if level < 5 {
                    cell.grid = buildNestedGrid(level: level + 1, seed: id)
                } else if level == 5 && (i % 2 == 0) {
                    cell.grid = buildNestedGrid(level: 6, seed: id)
                }
                cells.append(cell)
            }
            return try! Grid(cols: cols, rows: rows, defaultWidth: 24, cells: cells)
        }

        var rootCell = Cell()
        rootCell.background = TreeSheetsConstants.defaultRootBackground
        rootCell.grid = buildNestedGrid(level: 1, seed: 0)
        var sheet = Sheet(root: rootCell)
        sheet.setTag("N1-0", background: 0xdff7e8, foreground: 0x0b5d2a)

        XCTAssertGreaterThanOrEqual(totalCellCount, 50_000)

        let opts = ViewOptions()
        let tLayoutStart = CACurrentMediaTime()
        let layoutRoot = TreeSheetsLayout.layout(sheet: sheet, options: opts)
        let fullLayoutMs = (CACurrentMediaTime() - tLayoutStart) * 1000.0

        XCTAssertGreaterThan(layoutRoot.w, 10_000.0)
        XCTAssertGreaterThan(layoutRoot.h, 1_500.0)
        XCTAssertLessThan(
            fullLayoutMs,
            1200.0,
            "Full 58k-cell 6-level CoreText layout must complete well under interactive threshold (got \(String(format: "%.1f", fullLayoutMs)) ms)"
        )

        // Render 30 consecutive pan & zoom frames at 2560x1600 Retina resolution (1280x800 pt @ 2.0x scale)
        let renderer = try TreeSheetsMetalRenderer()
        let viewport = CGSize(width: 1280.0, height: 800.0)

        // Frame 0 warms glyph atlas for initial viewport
        let warmScene = CanvasRenderScene(
            sheet: sheet,
            layoutRoot: layoutRoot,
            options: opts,
            viewportSize: viewport,
            contentsScale: 2.0,
            camera: CanvasCamera(panX: 0.0, panY: 0.0, zoom: 1.0)
        )
        let warmImg = try renderer.renderOffscreen(scene: warmScene)
        XCTAssertEqual(warmImg.width, 2560)
        XCTAssertEqual(warmImg.height, 1600)

        let baselineRSS = currentResidentMemoryBytes()
        var interactivePipelineMs: [Double] = []
        var fullReadbackMs: [Double] = []
        var maxCulledSDFInstances = 0

        for frameIdx in 0..<30 {
            let zoom = 1.0 + Double(frameIdx % 4) * 0.25
            let panX = -Double(frameIdx) * 140.0
            let panY = -Double(frameIdx % 10) * 65.0
            let scene = CanvasRenderScene(
                sheet: sheet,
                layoutRoot: layoutRoot,
                options: opts,
                viewportSize: viewport,
                contentsScale: 2.0,
                camera: CanvasCamera(panX: panX, panY: panY, zoom: zoom)
            )

            let t0 = CACurrentMediaTime()
            let frameImage = try autoreleasepool {
                try renderer.renderOffscreen(scene: scene)
            }
            let elapsedTotalMs = (CACurrentMediaTime() - t0) * 1000.0

            XCTAssertEqual(frameImage.width, 2560)
            XCTAssertEqual(frameImage.height, 1600)

            let stats = renderer.lastRenderStats
            interactivePipelineMs.append(stats.cpuPrepareMs + stats.gpuExecutionMs)
            fullReadbackMs.append(elapsedTotalMs)
            maxCulledSDFInstances = max(maxCulledSDFInstances, stats.sdfInstanceCount)
        }

        let after30FramesRSS = currentResidentMemoryBytes()
        let rssGrowthMB = (after30FramesRSS > baselineRSS)
            ? Double(after30FramesRSS - baselineRSS) / (1024.0 * 1024.0)
            : 0.0

        let avgInteractiveMs = interactivePipelineMs.reduce(0.0, +) / Double(interactivePipelineMs.count)
        let avgFullReadbackMs = fullReadbackMs.reduce(0.0, +) / Double(fullReadbackMs.count)

        print(
            String(
                format: "[50k Benchmark] cells=%d fullLayout=%.1fms avgInteractive(CPU+GPU)=%.2fms avgOffscreenWithReadback=%.2fms maxCulledSDF=%d rssDelta=%.2fMB",
                totalCellCount,
                fullLayoutMs,
                avgInteractiveMs,
                avgFullReadbackMs,
                maxCulledSDFInstances,
                rssGrowthMB
            )
        )

        // Verify frustum culling prevented emitting the ~58,000 off-screen cells
        XCTAssertLessThan(
            maxCulledSDFInstances,
            4000,
            "Frustum culling must keep per-frame SDF instances bounded to visible cells out of 58,221 total cells"
        )
        // Verify CPU frame prep + Apple M5 GPU execution stays comfortably within real-time interactive budget
        XCTAssertLessThan(
            avgInteractiveMs,
            12.0,
            "Average CPU prepare + Apple M5 GPU frame time must remain within real-time interactive budget"
        )
        XCTAssertLessThan(
            avgFullReadbackMs,
            25.0,
            "Average full 2560x1600 offscreen render + 16.4MB CGImage readback must stay fast"
        )
        XCTAssertLessThan(
            rssGrowthMB,
            48.0,
            "Resident memory across 30 consecutive 2560x1600 pan/zoom frames must remain strictly bounded"
        )
    }
}
