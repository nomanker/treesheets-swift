import CoreGraphics
import Foundation
import Metal
import simd
import XCTest
import TreeSheetsCore
@testable import TreeSheetsMetal

/// Real Apple Silicon Metal GPU verification for user-confirmed:
/// - **方案 A (`SmoothCameraZoomTransitionPlugin` / `"smoothCameraZoom"` / `"镜头丝滑推拉"`)** as #1 default transition plugin.
/// - **高亮 3 (Clean normal selection landing)**: ZERO flashing blue `landingPulse` overlay on Zoom Out.
@MainActor
final class Wave64SmoothCameraZoomAndCleanLandingTests: XCTestCase {

    private func makeNestedSheet() throws -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 3, defaultWidth: 80)
        guard var rootGrid = sheet.root.grid else { return SheetDocument(doc: sheet) }
        for idx in 0..<9 {
            rootGrid.cells[idx].text = "Cell \(idx)"
        }
        // Give center cell (1,1) = index 4 a 2x2 subgrid
        var subGrid = try Grid(cols: 2, rows: 2)
        subGrid.cells[0].text = "Sub A"
        subGrid.cells[1].text = "Sub B"
        subGrid.cells[2].text = "Sub C"
        subGrid.cells[3].text = "Sub D"
        rootGrid.cells[4].text = "Core Module"
        rootGrid.cells[4].grid = subGrid
        sheet.root.grid = rootGrid
        sheet.selection = GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1)
        return SheetDocument(doc: sheet, name: "camera_zoom_test.cts")
    }

    private func imageBytes(_ image: CGImage) -> Data {
        (image.dataProvider?.data as Data?) ?? Data()
    }

    func testSmoothCameraZoomIsNumberOneDefaultAndHasExactPhysicalCameraLock() throws {
        let registry = HierarchyTransitionRegistry()
        XCTAssertEqual(HierarchyTransitionRegistry.defaultPluginID, SmoothCameraZoomTransitionPlugin.pluginID)
        XCTAssertEqual(registry.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)
        XCTAssertEqual(registry.plugin(for: "nonexistent-id").id, SmoothCameraZoomTransitionPlugin.pluginID)
        XCTAssertTrue(HierarchyTransitionRegistry.builtInIDs.contains(SmoothCameraZoomTransitionPlugin.pluginID))

        let plugin = SmoothCameraZoomTransitionPlugin()
        let vp = CGSize(width: 1000, height: 700)
        let src = CGRect(x: 380, y: 270, width: 240, height: 140)
        let dst = CGRect(x: 100, y: 80, width: 800, height: 540)

        // Zoom In: exact 1:1 physical camera scale & center lock, zero dim, zero focus ring, zero spatialGather cutout
        let in0 = plugin.evaluate(progress: 0.0, direction: .zoomIn, sourceRect: src, targetRect: dst, viewportSize: vp)
        XCTAssertEqual(in0.outgoingScale, 1.0, accuracy: 1e-4)
        XCTAssertEqual(in0.outgoingOffset.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(in0.outgoingOffset.y, 0.0, accuracy: 1e-3)
        XCTAssertEqual(in0.outgoingOpacity, 1.0, accuracy: 1e-4)
        XCTAssertEqual(in0.incomingOpacity, 0.0, accuracy: 1e-4)
        XCTAssertEqual(in0.outgoingDim, 0.0)
        XCTAssertEqual(in0.focusRingOpacity, 0.0)
        XCTAssertNil(in0.spatialGather)
        XCTAssertNotNil(in0.smoothCameraZoom)

        let inMid = plugin.evaluate(progress: 0.45, direction: .zoomIn, sourceRect: src, targetRect: dst, viewportSize: vp)
        XCTAssertGreaterThan(inMid.outgoingScale, 1.0)
        XCTAssertLessThan(inMid.incomingScale, 1.0)
        XCTAssertEqual(inMid.outgoingDim, 0.0)
        XCTAssertEqual(inMid.focusRingOpacity, 0.0)
        XCTAssertNil(inMid.spatialGather)
        // Verify src center in outgoing and dst center in incoming map to the EXACT same screen point!
        let outScreenX = Float(src.midX) * inMid.outgoingScale + inMid.outgoingOffset.x
        let outScreenY = Float(src.midY) * inMid.outgoingScale + inMid.outgoingOffset.y
        let inScreenX = Float(dst.midX) * inMid.incomingScale + inMid.incomingOffset.x
        let inScreenY = Float(dst.midY) * inMid.incomingScale + inMid.incomingOffset.y
        XCTAssertEqual(outScreenX, inScreenX, accuracy: 0.5)
        XCTAssertEqual(outScreenY, inScreenY, accuracy: 0.5)

        let in1 = plugin.evaluate(progress: 1.0, direction: .zoomIn, sourceRect: src, targetRect: dst, viewportSize: vp)
        XCTAssertEqual(in1.incomingScale, 1.0, accuracy: 1e-4)
        XCTAssertEqual(in1.incomingOffset.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(in1.incomingOffset.y, 0.0, accuracy: 1e-3)
        XCTAssertEqual(in1.incomingOpacity, 1.0, accuracy: 1e-4)
        XCTAssertEqual(in1.outgoingOpacity, 0.0, accuracy: 1e-4)
        XCTAssertEqual(in1.smoothCameraZoom?.unclippedChildMix ?? 0, 1.0, accuracy: 1e-4)

        // Zoom Out: exact inverse endpoints & zero focus ring / dim
        let out0 = plugin.evaluate(progress: 0.0, direction: .zoomOut, sourceRect: dst, targetRect: src, viewportSize: vp)
        XCTAssertEqual(out0.outgoingScale, 1.0, accuracy: 1e-4)
        XCTAssertEqual(out0.outgoingOffset.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(out0.outgoingOffset.y, 0.0, accuracy: 1e-3)
        XCTAssertEqual(out0.outgoingOpacity, 1.0, accuracy: 1e-4)
        XCTAssertEqual(out0.incomingOpacity, 0.0, accuracy: 1e-4)
        XCTAssertEqual(out0.focusRingOpacity, 0.0)
        XCTAssertEqual(out0.smoothCameraZoom?.unclippedChildMix ?? 0, 1.0, accuracy: 1e-4)

        let out1 = plugin.evaluate(progress: 1.0, direction: .zoomOut, sourceRect: dst, targetRect: src, viewportSize: vp)
        XCTAssertEqual(out1.incomingScale, 1.0, accuracy: 1e-4)
        XCTAssertEqual(out1.incomingOffset.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(out1.incomingOffset.y, 0.0, accuracy: 1e-3)
        XCTAssertEqual(out1.incomingOpacity, 1.0, accuracy: 1e-4)
        XCTAssertEqual(out1.outgoingOpacity, 0.0, accuracy: 1e-4)
        XCTAssertEqual(out1.focusRingOpacity, 0.0)
    }

    func testRealMetalGPUSmoothCameraZoomAndZeroBlinkingBlueLandingPulse() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU device available")
        }
        let renderer = try TreeSheetsMetalRenderer(device: device)
        let doc = try makeNestedSheet()
        let config = CanvasHostConfiguration(
            animationsEnabled: true
        )
        XCTAssertEqual(config.hierarchyTransitionPluginID, SmoothCameraZoomTransitionPlugin.pluginID)

        let controller = CanvasInteractionController(
            document: doc,
            configuration: config,
            viewportSize: CGSize(width: 800, height: 600),
            contentsScale: 2.0
        )

        // Render baseline L0
        let baseScene = controller.buildRenderScene(caretVisible: false)
        let basePixels = imageBytes(try renderer.renderOffscreen(scene: baseScene))
        XCTAssertFalse(basePixels.isEmpty)

        // Zoom In (L0 -> L1) using default SmoothCameraZoomTransitionPlugin
        _ = doc.zoom(1)
        XCTAssertEqual(doc.doc.view, [4])
        controller.syncDocumentAndConfiguration(document: doc, configuration: config)
        let inTrans = try XCTUnwrap(controller.activeHierarchyTransition)
        XCTAssertEqual(inTrans.pluginID, SmoothCameraZoomTransitionPlugin.pluginID)
        XCTAssertEqual(inTrans.direction, .zoomIn)
        XCTAssertNil(controller.landingPulse, "Highlight 3: no flashing blue landing pulse")

        // Step mid-flight & render real GPU frame
        _ = controller.tickAnimation(at: inTrans.startTime + inTrans.duration * 0.5)
        let midInScene = controller.buildRenderScene(caretVisible: false)
        let midInPixels = imageBytes(try renderer.renderOffscreen(scene: midInScene))
        XCTAssertNotEqual(midInPixels, basePixels, "Mid-flight GPU frame must visually advance")

        // Settle Zoom In
        _ = controller.tickAnimation(at: inTrans.startTime + inTrans.duration + 0.05)
        XCTAssertNil(controller.activeHierarchyTransition)
        XCTAssertNil(controller.landingPulse)
        XCTAssertFalse(controller.needsDisplayLink)
        let settledL1Scene = controller.buildRenderScene(caretVisible: false)
        _ = try renderer.renderOffscreen(scene: settledL1Scene)

        // Zoom Out (L1 -> L0) — must have smooth camera pull-back AND ZERO flashing blue landingPulse!
        _ = doc.zoom(-1)
        XCTAssertEqual(doc.doc.view, [])
        controller.syncDocumentAndConfiguration(document: doc, configuration: config)
        let outTrans = try XCTUnwrap(controller.activeHierarchyTransition)
        XCTAssertEqual(outTrans.pluginID, SmoothCameraZoomTransitionPlugin.pluginID)
        XCTAssertEqual(outTrans.direction, .zoomOut)
        XCTAssertNil(controller.landingPulse, "Highlight 3: Zoom Out must NEVER trigger a blinking blue landing pulse")

        // Mid-flight Zoom Out GPU render
        _ = controller.tickAnimation(at: outTrans.startTime + outTrans.duration * 0.5)
        let midOutScene = controller.buildRenderScene(caretVisible: false)
        XCTAssertNil(midOutScene.landingPulseRect)
        XCTAssertEqual(midOutScene.landingPulseOpacity, 0.0)
        _ = try renderer.renderOffscreen(scene: midOutScene)

        // Settle Zoom Out — lands directly onto normal TreeSheets selection box with 0% DisplayLink idle
        _ = controller.tickAnimation(at: outTrans.startTime + outTrans.duration + 0.05)
        XCTAssertNil(controller.activeHierarchyTransition)
        XCTAssertNil(controller.landingPulse)
        XCTAssertFalse(controller.needsDisplayLink)
        let landedL0Scene = controller.buildRenderScene(caretVisible: false)
        XCTAssertNil(landedL0Scene.landingPulseRect)
        XCTAssertEqual(landedL0Scene.landingPulseOpacity, 0.0)
        let landedPixels = imageBytes(try renderer.renderOffscreen(scene: landedL0Scene))
        let freshSteadyScene = CanvasRenderScene(
            sheet: doc.doc,
            layoutRoot: landedL0Scene.layoutRoot,
            options: config.viewOptions,
            viewportSize: CGSize(width: 800, height: 600),
            contentsScale: 2.0,
            camera: landedL0Scene.camera,
            canvasBackground: doc.doc.root.background,
            inverted: false
        )
        let freshSteadyPixels = imageBytes(try renderer.renderOffscreen(scene: freshSteadyScene))
        XCTAssertEqual(landedPixels, freshSteadyPixels, "Zoom Out must settle bit-identically onto clean steady-state L0 with zero blue pulse overlay")
    }
}
