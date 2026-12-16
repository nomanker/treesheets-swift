import AppKit
import CoreGraphics
import Metal
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 60 Real Apple Silicon Metal GPU Dual-Pane Linked-View Rendering & Deleted-Subgrid Zoom-Out Verification:
/// 1. Two linked `SheetDocument` instances (Pane A at `L0`, Pane B zoomed at `L1`) backed by independent
///    `CanvasInteractionController`s and real Apple Silicon `TreeSheetsMetalRenderer`:
///    - Triggering a `Spatial Gather & Disperse` zoom transition in Pane A leaves Pane B's
///      `activeHierarchyTransition == nil`, `L1` view, and GPU RGBA frame completely undisturbed.
///    - Deleting Pane B's zoomed subgrid from Pane A and calling `paneB.syncDocumentState(from: paneA)`
///      cleanly zooms Pane B back out to `L0` (`paneB.doc.view == []`), clamps selection to valid bounds,
///      renders crisp non-blank GPU RGBA frames on both panes, and settles to `needsDisplayLink == false`.
///    - Running `paneB.undo()` and syncing back to Pane A restores the deleted subgrid on BOTH panes with
///      valid GPU RGBA rendering.
final class Wave60LinkedPaneMetalDualRenderTests: XCTestCase {

    // MARK: - Helpers

    private func makeLinkedSheetDocument() throws -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.background = 0xFFFFFF
        sheet.root.grid?.widths = [180, 180]

        var subAlpha = try Grid(cols: 2, rows: 2)
        subAlpha.widths = [130, 130]
        subAlpha.cells[0].text = "Sub Alpha 1"
        subAlpha.cells[0].background = 0xCCE8FF
        subAlpha.cells[1].text = "Sub Alpha 2"
        subAlpha.cells[1].background = 0xFFE5CC
        subAlpha.cells[2].text = "Sub Alpha 3"
        subAlpha.cells[2].background = 0xD8F8E1
        subAlpha.cells[3].text = "Sub Alpha 4"
        subAlpha.cells[3].background = 0xFFE4EC

        var subBeta = try Grid(cols: 2, rows: 1)
        subBeta.widths = [140, 140]
        subBeta.cells[0].text = "Beta Child 1"
        subBeta.cells[0].background = 0xE2DCFF
        subBeta.cells[1].text = "Beta Child 2"
        subBeta.cells[1].background = 0xFFF3CC

        sheet.root.grid?.cells[0].text = "Alpha Hub"
        sheet.root.grid?.cells[0].background = 0xFFF0B8
        sheet.root.grid?.cells[0].grid = subAlpha

        sheet.root.grid?.cells[1].text = "Beta Hub"
        sheet.root.grid?.cells[1].background = 0xD9F2F8
        sheet.root.grid?.cells[1].grid = subBeta

        sheet.root.grid?.cells[2].text = "Notes"
        sheet.root.grid?.cells[2].background = 0xF4FBF4

        sheet.root.grid?.cells[3].text = "Summary"
        sheet.root.grid?.cells[3].background = 0xF5F4FF

        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        return SheetDocument(doc: sheet)
    }

    private func extractRGBA(_ image: CGImage) -> [UInt8] {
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
            return []
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return buf
    }

    private func pixelChecksum(_ image: CGImage) -> UInt64 {
        let pixels = extractRGBA(image)
        var hash: UInt64 = 14695981039346656037
        for b in pixels {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return hash
    }

    private func assertNonBlankGPUFrame(
        _ image: CGImage,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThan(image.width, 0, "\(label): width must be > 0", file: file, line: line)
        XCTAssertGreaterThan(image.height, 0, "\(label): height must be > 0", file: file, line: line)
        let pixels = extractRGBA(image)
        XCTAssertFalse(pixels.isEmpty, "\(label): pixel buffer must not be empty", file: file, line: line)

        var distinctRGB = Set<UInt32>()
        var opaqueCount = 0
        let totalPixels = image.width * image.height
        let stridePixels = max(1, totalPixels / 4096)
        var i = 0
        while i < totalPixels {
            let idx = i * 4
            let r = UInt32(pixels[idx])
            let g = UInt32(pixels[idx + 1])
            let b = UInt32(pixels[idx + 2])
            let a = pixels[idx + 3]
            if a == 255 { opaqueCount += 1 }
            distinctRGB.insert((r << 16) | (g << 8) | b)
            i += stridePixels
        }
        XCTAssertGreaterThan(opaqueCount, 0, "\(label): expected opaque GPU output pixels", file: file, line: line)
        XCTAssertGreaterThanOrEqual(
            distinctRGB.count,
            3,
            "\(label): GPU frame appears blank/monochrome (distinct RGB = \(distinctRGB.count))",
            file: file,
            line: line
        )
    }

    // MARK: - Dual-Pane Linked Metal GPU Rendering, Deleted-Subgrid Zoom-Out & Cross-Pane Undo Restoration

    @MainActor
    func testDualPaneLinkedMetalTransitionIsolationDeletedSubgridZoomOutAndUndoRestore() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal GPU device available")
        }

        let sharedRenderer = try TreeSheetsMetalRenderer()
        let paneA = try makeLinkedSheetDocument()
        let paneB = SheetDocument(doc: paneA.doc, name: paneA.name, fileURL: paneA.fileURL, printing: paneA.printing)
        paneB.syncDocumentState(from: paneA)

        // Pane A stays at L0 (`[]`), Pane B zooms into L1 (`[0]`) and selects cell `(1, 1)` inside `[0]`.
        paneB.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(paneB.zoom(1))
        XCTAssertEqual(paneB.doc.view, [0])
        paneB.choose(GridSelection(grid: [0], x: 1, y: 1, w: 1, h: 1))
        XCTAssertEqual(paneA.doc.view, [])

        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvasA = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: paneA,
            configuration: config,
            renderer: sharedRenderer
        )
        let canvasB = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: paneB,
            configuration: config,
            renderer: sharedRenderer
        )

        // Prime steady-state GPU frames on both panes
        let frameA0 = try canvasA.renderOffscreenImage()
        let frameB1 = try canvasB.renderOffscreenImage()
        assertNonBlankGPUFrame(frameA0, label: "PaneA.L0.initial")
        assertNonBlankGPUFrame(frameB1, label: "PaneB.L1.initial")
        XCTAssertNotEqual(pixelChecksum(frameA0), pixelChecksum(frameB1), "Pane A (L0) and Pane B (L1) must render distinct GPU frames")
        XCTAssertFalse(canvasA.controller.needsDisplayLink)
        XCTAssertFalse(canvasB.controller.needsDisplayLink)

        // 1. Trigger a `Spatial Gather & Disperse` zoom-in transition on Pane A (`[] -> [1]`)
        paneA.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        XCTAssertTrue(paneA.zoom(1))
        XCTAssertEqual(paneA.doc.view, [1])
        canvasA.applyHostUpdate(document: paneA, configuration: config, delegate: nil)

        let transA = try XCTUnwrap(canvasA.controller.activeHierarchyTransition, "Pane A zoom must start Spatial Gather transition")
        XCTAssertEqual(transA.pluginID, SpatialGatherTransitionPlugin.pluginID)
        XCTAssertTrue(canvasA.controller.needsDisplayLink)

        canvasA.stepDisplayLink(at: transA.startTime + transA.duration * 0.45)
        let frameAMid = try canvasA.renderOffscreenImage()
        assertNonBlankGPUFrame(frameAMid, label: "PaneA.SpatialGather.midFlight")

        // Verify Pane B is 100% undisturbed during Pane A's mid-flight transition!
        XCTAssertNil(canvasB.controller.activeHierarchyTransition, "Pane A transition must not affect Pane B")
        XCTAssertFalse(canvasB.controller.needsDisplayLink, "Pane B DisplayLink must stay idle")
        XCTAssertEqual(paneB.doc.view, [0], "Pane B must remain at L1 [0]")
        let frameBDuringPaneATransition = try canvasB.renderOffscreenImage()
        XCTAssertEqual(
            pixelChecksum(frameBDuringPaneATransition),
            pixelChecksum(frameB1),
            "Pane B's L1 GPU frame must be pixel-identical while Pane A animates"
        )

        // Settle Pane A transition & zoom Pane A back out to L0
        canvasA.stepDisplayLink(at: transA.startTime + transA.duration + 1.0)
        XCTAssertNil(canvasA.controller.activeHierarchyTransition)
        XCTAssertFalse(canvasA.controller.needsDisplayLink)

        XCTAssertTrue(paneA.zoom(-1))
        XCTAssertEqual(paneA.doc.view, [])
        canvasA.applyHostUpdate(document: paneA, configuration: config, delegate: nil)
        if let zoomOutA = canvasA.controller.activeHierarchyTransition {
            canvasA.stepDisplayLink(at: zoomOutA.startTime + zoomOutA.duration + 1.0)
        }
        _ = try canvasA.renderOffscreenImage()
        XCTAssertFalse(canvasA.controller.needsDisplayLink)

        // 2. Delete Pane B's zoomed subgrid (`[0]`) from Pane A and sync to Pane B
        paneA.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        paneA.change {
            paneA.doc.root.modifyCell(at: [0]) { cell in
                cell.grid = nil
                cell.text = "Deleted Subgrid Hub"
            }
        }
        XCTAssertNil(paneA.doc.cell(at: [0])?.grid)
        XCTAssertTrue(paneA.canUndo)

        paneB.syncDocumentState(from: paneA)

        // Pane B must cleanly zoom out to L0, clamp selection to valid bounds, and inherit Undo stack!
        XCTAssertEqual(paneB.doc.view, [], "Deleting Pane B's zoomed subgrid must safely zoom Pane B back out to L0")
        let clampedSel = try XCTUnwrap(paneB.doc.selection)
        XCTAssertEqual(clampedSel.grid, [], "Clamped selection must live inside L0")
        XCTAssertEqual(clampedSel.x, 0)
        XCTAssertEqual(clampedSel.y, 0)
        XCTAssertEqual(clampedSel.w, 1)
        XCTAssertEqual(clampedSel.h, 1)
        XCTAssertTrue(paneB.canUndo, "Pane B must receive Undo stack from Pane A")
        XCTAssertEqual(paneB.revision, paneA.revision)
        XCTAssertEqual(paneB.dirty, paneA.dirty)

        canvasA.applyHostUpdate(document: paneA, configuration: config, delegate: nil)
        canvasB.applyHostUpdate(document: paneB, configuration: config, delegate: nil)

        // If Pane B triggered a smooth zoom-out transition, render mid-flight and step to clean idle settle
        if let transBOut = canvasB.controller.activeHierarchyTransition {
            canvasB.stepDisplayLink(at: transBOut.startTime + transBOut.duration * 0.5)
            let frameBMidOut = try canvasB.renderOffscreenImage()
            assertNonBlankGPUFrame(frameBMidOut, label: "PaneB.zoomOut.midFlight")
            canvasB.stepDisplayLink(at: transBOut.startTime + transBOut.duration + 1.0)
        }
        if let pulse = canvasB.controller.landingPulse {
            canvasB.stepDisplayLink(at: pulse.startTime + pulse.duration + 0.2)
        }

        let frameAAfterDelete = try canvasA.renderOffscreenImage()
        let frameBAfterDelete = try canvasB.renderOffscreenImage()
        assertNonBlankGPUFrame(frameAAfterDelete, label: "PaneA.afterSubgridDelete")
        assertNonBlankGPUFrame(frameBAfterDelete, label: "PaneB.afterSubgridDelete.L0")
        XCTAssertNil(canvasA.controller.activeHierarchyTransition)
        XCTAssertNil(canvasB.controller.activeHierarchyTransition)
        XCTAssertFalse(canvasA.controller.needsDisplayLink, "Pane A must settle to idle DisplayLink")
        XCTAssertFalse(canvasB.controller.needsDisplayLink, "Pane B must settle to idle DisplayLink after zoom-out")

        // 3. Execute `paneB.undo()` and sync back to Pane A -> deleted subgrid restored on BOTH panes!
        XCTAssertTrue(paneB.undo(), "Undo from Pane B must succeed after cross-pane edit")
        paneA.syncDocumentState(from: paneB)

        XCTAssertEqual(paneA.doc.cell(at: [0])?.text, "Alpha Hub")
        XCTAssertEqual(paneB.doc.cell(at: [0])?.text, "Alpha Hub")
        XCTAssertEqual(paneA.doc.cell(at: [0])?.grid?.cols, 2)
        XCTAssertEqual(paneB.doc.cell(at: [0])?.grid?.cols, 2)
        XCTAssertEqual(paneA.doc.cell(at: [0, 0])?.text, "Sub Alpha 1")
        XCTAssertEqual(paneB.doc.cell(at: [0, 0])?.text, "Sub Alpha 1")
        XCTAssertTrue(paneA.canRedo, "Pane A must inherit Redo stack after Pane B undo")
        XCTAssertTrue(paneB.canRedo)

        canvasA.applyHostUpdate(document: paneA, configuration: config, delegate: nil)
        canvasB.applyHostUpdate(document: paneB, configuration: config, delegate: nil)

        let frameARestored = try canvasA.renderOffscreenImage()
        let frameBRestored = try canvasB.renderOffscreenImage()
        assertNonBlankGPUFrame(frameARestored, label: "PaneA.afterCrossPaneUndoRestore")
        assertNonBlankGPUFrame(frameBRestored, label: "PaneB.afterCrossPaneUndoRestore")
        XCTAssertNotEqual(
            pixelChecksum(frameARestored),
            pixelChecksum(frameAAfterDelete),
            "Pane A GPU output must reflect restored subgrid after cross-pane undo"
        )
        XCTAssertNotEqual(
            pixelChecksum(frameBRestored),
            pixelChecksum(frameBAfterDelete),
            "Pane B GPU output must reflect restored subgrid after cross-pane undo"
        )
        XCTAssertFalse(canvasA.controller.needsDisplayLink)
        XCTAssertFalse(canvasB.controller.needsDisplayLink)
    }
}
