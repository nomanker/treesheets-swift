import AppKit
import CoreGraphics
import Foundation
import simd
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 49 Metal GPU & Vector PDF verification tests covering:
/// 1. Distinct Apple Silicon Metal GPU offscreen pixel checksums & Vector PDF bytes across
///    `BORD0` (`spacing = 1`) vs `BORD5` (`spacing = 6`) and `ROUND0` (`roundness = 0`) vs
///    `ROUND6` (`roundness = 6`) on `DS_BLOBSHIER` bubbles.
/// 2. Real Metal GPU directional lateral slide-morph triggered by cyclic `NEXTSIBLING` /
///    `PREVSIBLING` sibling subgrid stepping (skipping leaf cells without subgrids).
final class Wave49BordRoundAndSiblingGlideMetalTests: XCTestCase {

    private func pixelChecksum(_ image: CGImage) -> UInt64 {
        let w = image.width
        let h = image.height
        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 0, count: bytesPerRow * h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else {
            return 0
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var hash: UInt64 = 14695981039346656037
        for b in buf {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return hash
    }

    // MARK: - 1. Metal GPU + Vector PDF Pixel/Byte Parity for `BORD0` vs `BORD5` & `ROUND0` vs `ROUND6`

    @MainActor
    func testMetalGPUAndPDFDistinctPixelsForBord0VsBord5AndRound0VsRound6() throws {
        // Part A: `BORD0` (spacing = 1) vs `BORD5` (spacing = 6) on `DS_GRID`
        var gridSheet = Sheet.makeEmpty(cols: 2, rows: 2)
        gridSheet.root.grid?.border = 0x223355
        gridSheet.root.grid![0, 0].text = "Bordered A"
        gridSheet.root.grid![1, 0].text = "Bordered B"
        gridSheet.root.grid![0, 1].text = "Bordered C"
        gridSheet.root.grid![1, 1].text = "Bordered D"
        gridSheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)

        let gridDoc = SheetDocument(doc: gridSheet)
        var opts = EditCommandOptions()
        XCTAssertTrue(try TreeSheetsEditCommands.execute("BORD0", on: gridDoc, options: &opts))
        XCTAssertEqual(gridDoc.doc.root.grid?.spacing, 1)

        var cfg = CanvasHostConfiguration()
        cfg.animationsEnabled = false
        cfg.viewOptions.roundness = 3.0

        let gridCanvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 320),
            document: gridDoc,
            configuration: cfg
        )
        gridCanvas.controller.updateViewportSize(CGSize(width: 480, height: 320))
        let imgBord0 = try gridCanvas.renderOffscreenImage()
        let hashBord0 = pixelChecksum(imgBord0)
        let pdfBord0 = try TreeSheetsVectorPDFRenderer.renderPDF(sheet: gridDoc.doc, options: cfg.viewOptions)

        XCTAssertTrue(try TreeSheetsEditCommands.execute("BORD5", on: gridDoc, options: &opts))
        XCTAssertEqual(gridDoc.doc.root.grid?.spacing, 6)
        gridCanvas.applyHostUpdate(document: gridDoc, configuration: cfg, delegate: nil)
        let imgBord5 = try gridCanvas.renderOffscreenImage()
        let hashBord5 = pixelChecksum(imgBord5)
        let pdfBord5 = try TreeSheetsVectorPDFRenderer.renderPDF(sheet: gridDoc.doc, options: cfg.viewOptions)

        XCTAssertNotEqual(hashBord0, hashBord5, "Metal GPU rendered pixels must visibly differ between BORD0 and BORD5")
        XCTAssertNotEqual(pdfBord0, pdfBord5, "Vector PDF output must visibly differ between BORD0 and BORD5")

        // Part B: `ROUND0` (roundness = 0) vs `ROUND6` (roundness = 6) on `DS_BLOBSHIER` bubbles
        var bubbleSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        bubbleSheet.root.draw = 1 // DS_BLOBSHIER
        bubbleSheet.root.grid![0, 0].text = "Bubble Alpha"
        bubbleSheet.root.grid![0, 0].draw = 1
        bubbleSheet.root.grid![0, 0].background = 0xffa94d
        bubbleSheet.root.grid![1, 0].text = "Bubble Beta"
        bubbleSheet.root.grid![1, 0].draw = 1
        bubbleSheet.root.grid![1, 0].background = 0x4dabf7
        bubbleSheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        let bubbleDoc = SheetDocument(doc: bubbleSheet)

        var cfgR0 = CanvasHostConfiguration()
        cfgR0.animationsEnabled = false
        cfgR0.viewOptions.roundness = 0.0

        let bubbleCanvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 240),
            document: bubbleDoc,
            configuration: cfgR0
        )
        bubbleCanvas.controller.updateViewportSize(CGSize(width: 480, height: 240))
        let imgRound0 = try bubbleCanvas.renderOffscreenImage()
        let hashRound0 = pixelChecksum(imgRound0)
        let pdfRound0 = try TreeSheetsVectorPDFRenderer.renderPDF(sheet: bubbleDoc.doc, options: cfgR0.viewOptions)

        var cfgR6 = cfgR0
        cfgR6.viewOptions.roundness = 6.0
        bubbleCanvas.applyHostUpdate(document: bubbleDoc, configuration: cfgR6, delegate: nil)
        let imgRound6 = try bubbleCanvas.renderOffscreenImage()
        let hashRound6 = pixelChecksum(imgRound6)
        let pdfRound6 = try TreeSheetsVectorPDFRenderer.renderPDF(sheet: bubbleDoc.doc, options: cfgR6.viewOptions)

        XCTAssertNotEqual(hashRound0, hashRound6, "Metal GPU rendered DS_BLOBSHIER bubbles must visibly differ between ROUND0 and ROUND6")
        XCTAssertNotEqual(pdfRound0, pdfRound6, "Vector PDF DS_BLOBSHIER bubbles must visibly differ between ROUND0 and ROUND6")
    }

    // MARK: - 2. Real Metal GPU Directional Lateral Slide-Morph on Sibling Subgrid Stepping

    @MainActor
    func testMetalGPUDirectionalLateralSlideMorphFromSiblingSubgridStepping() throws {
        // Confirm SpatialGatherTransitionPlugin stays #1 default transition plugin
        XCTAssertEqual(HierarchyTransitionRegistry.shared.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        // 2x2 parent with 3 sibling subgrids at [0], [1], [3] (cell [2] is a leaf cell)
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        let subgridSpecs: [(idx: Int, title: String, bg: UInt32, childBg: UInt32)] = [
            (0, "Alpha", 0xffd6d6, 0xff6b6b),
            (1, "Bravo", 0xd6ffe0, 0x51cf66),
            (3, "Delta", 0xfff3d6, 0xfcc419)
        ]
        for spec in subgridSpecs {
            sheet.root.grid?.cells[spec.idx].text = spec.title
            sheet.root.grid?.cells[spec.idx].background = spec.bg
            var c0 = Cell(text: "\(spec.title) Child 1")
            c0.background = spec.childBg
            var c1 = Cell(text: "\(spec.title) Child 2")
            c1.background = spec.bg
            var sub = try Grid(cols: 2, rows: 1, cells: [c0, c1])
            sub.widths = [54, 54]
            sheet.root.grid?.cells[spec.idx].grid = sub
        }
        sheet.root.grid?.cells[2].text = "Leaf"
        sheet.view = [0]
        sheet.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)

        let doc = SheetDocument(doc: sheet)
        var cfg = CanvasHostConfiguration()
        cfg.animationsEnabled = true
        cfg.hierarchyTransitionPluginID = SpatialGatherTransitionPlugin.pluginID
        cfg.hierarchyTransitionDurationScale = 1.0

        let canvasView = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 420),
            document: doc,
            configuration: cfg
        )
        let controller = canvasView.controller
        controller.updateViewportSize(CGSize(width: 640, height: 420))

        // Capture initial settled [0] frame
        let settled0Hash = pixelChecksum(try canvasView.renderOffscreenImage())

        // Simulate NEXTSIBLING cyclic sequence: [0] -> [1] -> [3] -> [0], then PREVSIBLING: [0] -> [3]
        let steps: [(targetIdx: Int, expectSignX: Float, expectSignY: Float, label: String)] = [
            (1,  1,  0, "NEXTSIBLING [0]->[1] (right)"),
            (3,  0,  1, "NEXTSIBLING [1]->[3] (down)"),
            (0, -1, -1, "NEXTSIBLING [3]->[0] (wrap up-left)"),
            (3,  1,  1, "PREVSIBLING [0]->[3] (wrap down-right)")
        ]

        var prevSettledHash = settled0Hash
        for step in steps {
            doc.doc.view = [step.targetIdx]
            doc.choose(GridSelection(grid: [step.targetIdx], x: 0, y: 0, w: 1, h: 1))
            canvasView.applyHostUpdate(document: doc, configuration: cfg, delegate: nil)

            let active = try XCTUnwrap(controller.activeHierarchyTransition, "Expected active lateral transition for \(step.label)")
            XCTAssertEqual(active.direction, .lateral, "\(step.label) must trigger .lateral direction")
            if step.expectSignX > 0 {
                XCTAssertGreaterThan(active.lateralDirection.x, 0.0, "\(step.label) lateralDirection.x > 0")
            } else if step.expectSignX < 0 {
                XCTAssertLessThan(active.lateralDirection.x, 0.0, "\(step.label) lateralDirection.x < 0")
            } else {
                XCTAssertEqual(active.lateralDirection.x, 0.0, accuracy: 1e-4, "\(step.label) lateralDirection.x == 0")
            }
            if step.expectSignY > 0 {
                XCTAssertGreaterThan(active.lateralDirection.y, 0.0, "\(step.label) lateralDirection.y > 0")
            } else if step.expectSignY < 0 {
                XCTAssertLessThan(active.lateralDirection.y, 0.0, "\(step.label) lateralDirection.y < 0")
            } else {
                XCTAssertEqual(active.lateralDirection.y, 0.0, accuracy: 1e-4, "\(step.label) lateralDirection.y == 0")
            }

            // Render mid-flight Metal GPU frame (t = 0.35)
            let midNow = active.startTime + active.duration * 0.35
            _ = controller.tickAnimation(at: midNow)
            let midHash = pixelChecksum(try canvasView.renderOffscreenImage())

            // Settle transition completely
            let doneNow = active.startTime + active.duration + 0.05
            _ = controller.tickAnimation(at: doneNow)
            XCTAssertNil(controller.activeHierarchyTransition, "\(step.label) must settle cleanly")
            let settledHash = pixelChecksum(try canvasView.renderOffscreenImage())

            XCTAssertNotEqual(midHash, prevSettledHash, "\(step.label) mid-flight GPU pixels must differ from outgoing frame")
            XCTAssertNotEqual(midHash, settledHash, "\(step.label) mid-flight GPU pixels must differ from settled incoming frame")
            XCTAssertNotEqual(settledHash, prevSettledHash, "\(step.label) settled incoming pixels must differ from outgoing pixels")
            prevSettledHash = settledHash
        }
    }
}
