import AppKit
import CoreGraphics
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

final class Wave38HierarchyTransitionPluginTests: XCTestCase {

    private struct CustomTestTransitionPlugin: HierarchyTransitionPlugin {
        let id = "customTestBounce"
        let displayName = "Custom Test Bounce"
        let descriptionText = "Test custom transition plugin"
        let defaultDuration: TimeInterval = 0.25

        func evaluate(
            progress: Double,
            direction: HierarchyTransitionDirection,
            sourceRect: CGRect,
            targetRect: CGRect,
            viewportSize: CGSize
        ) -> HierarchyTransitionFrame {
            HeroZoomMorphTransitionPlugin().evaluate(
                progress: progress,
                direction: direction,
                sourceRect: sourceRect,
                targetRect: targetRect,
                viewportSize: viewportSize
            )
        }
    }

    private func makeNestedSheetDocument() -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = "Root A"
        sheet.root.grid?.cells[0].background = 0xf4f8ff
        sheet.root.grid?.cells[1].text = "Section B"
        sheet.root.grid?.cells[1].background = 0xfff3d6

        var c0 = Cell(text: "Deep Item 1"); c0.background = 0xdcf5e8
        var c1 = Cell(text: "Deep Item 2"); c1.background = 0xdcf5e8
        var c2 = Cell(text: "Deep Item 3"); c2.background = 0xe6f0ff
        var c3 = Cell(text: "Deep Item 4"); c3.background = 0xe6f0ff
        var subGrid = try! Grid(cols: 2, rows: 2, cells: [c0, c1, c2, c3])
        subGrid.widths = [40, 40]
        sheet.root.grid?.cells[1].grid = subGrid
        sheet.root.grid?.cells[2].text = "Root C"
        sheet.root.grid?.cells[3].text = "Root D"
        sheet.selection = GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1)
        return SheetDocument(doc: sheet)
    }

    func testPluginRegistryCustomRegistrationAndReduceMotionFallback() {
        let registry = HierarchyTransitionRegistry()
        let ids = registry.allPlugins.map(\.id)
        XCTAssertEqual(ids, ["spatialGather", "heroZoom", "spatialDepth", "radialIris", "crossfade", "none"])

        // Reduce motion maps animated gather/hero/spatial/iris plugins to gentle crossfade, while keeping `none` instant.
        XCTAssertEqual(registry.resolvedPlugin(for: "spatialGather", reduceMotion: false).id, "spatialGather")
        XCTAssertEqual(registry.resolvedPlugin(for: "spatialGather", reduceMotion: true).id, "crossfade")
        XCTAssertEqual(registry.resolvedPlugin(for: "heroZoom", reduceMotion: false).id, "heroZoom")
        XCTAssertEqual(registry.resolvedPlugin(for: "heroZoom", reduceMotion: true).id, "crossfade")
        XCTAssertEqual(registry.resolvedPlugin(for: "spatialDepth", reduceMotion: true).id, "crossfade")
        XCTAssertEqual(registry.resolvedPlugin(for: "radialIris", reduceMotion: false).id, "radialIris")
        XCTAssertEqual(registry.resolvedPlugin(for: "radialIris", reduceMotion: true).id, "crossfade")
        XCTAssertEqual(registry.resolvedPlugin(for: "none", reduceMotion: true).id, "none")

        // Custom plugin registration & unregistration
        let custom = CustomTestTransitionPlugin()
        registry.register(custom)
        XCTAssertEqual(registry.plugin(for: "customTestBounce").id, "customTestBounce")
        XCTAssertTrue(registry.allPlugins.contains { $0.id == "customTestBounce" })
        registry.unregister(id: "customTestBounce")
        XCTAssertFalse(registry.allPlugins.contains { $0.id == "customTestBounce" })
    }

    func testHeroZoomAndSpatialDepthBoundaryContinuityInvariants() {
        let vp = CGSize(width: 900, height: 640)
        let smallCell = CGRect(x: 320, y: 120, width: 140, height: 70)
        let fullView = CGRect(x: 20, y: 20, width: 860, height: 600)

        for plugin in [HeroZoomMorphTransitionPlugin() as any HierarchyTransitionPlugin, SpatialDepthTransitionPlugin()] {
            // Zoom In: starts cleanly from outgoing (1.0x, alpha 1) and settles to incoming (1.0x, offset 0, alpha 1)
            let inStart = plugin.evaluate(progress: 0.0, direction: .zoomIn, sourceRect: smallCell, targetRect: fullView, viewportSize: vp)
            let inMid = plugin.evaluate(progress: 0.5, direction: .zoomIn, sourceRect: smallCell, targetRect: fullView, viewportSize: vp)
            let inEnd = plugin.evaluate(progress: 1.0, direction: .zoomIn, sourceRect: smallCell, targetRect: fullView, viewportSize: vp)

            XCTAssertEqual(inStart.outgoingScale, 1.0, accuracy: 0.001)
            XCTAssertEqual(inStart.outgoingOpacity, 1.0, accuracy: 0.001)
            XCTAssertLessThan(inStart.incomingScale, 0.5)
            XCTAssertGreaterThan(inMid.focusRingOpacity, 0.5)
            XCTAssertGreaterThan(inMid.outgoingScale, 1.05)
            XCTAssertEqual(inEnd.incomingScale, 1.0, accuracy: 0.001)
            XCTAssertEqual(inEnd.incomingOffset.x, 0.0, accuracy: 0.01)
            XCTAssertEqual(inEnd.incomingOffset.y, 0.0, accuracy: 0.01)
            XCTAssertEqual(inEnd.incomingOpacity, 1.0, accuracy: 0.001)
            XCTAssertEqual(inEnd.outgoingOpacity, 0.0, accuracy: 0.001)
            XCTAssertEqual(inEnd.focusRingOpacity, 0.0, accuracy: 0.001)

            // Zoom Out: starts cleanly with outgoing at 1.0x and shrinks into target cell while incoming settles to 1.0x
            let outStart = plugin.evaluate(progress: 0.0, direction: .zoomOut, sourceRect: fullView, targetRect: smallCell, viewportSize: vp)
            let outMid = plugin.evaluate(progress: 0.5, direction: .zoomOut, sourceRect: fullView, targetRect: smallCell, viewportSize: vp)
            let outEnd = plugin.evaluate(progress: 1.0, direction: .zoomOut, sourceRect: fullView, targetRect: smallCell, viewportSize: vp)

            XCTAssertEqual(outStart.outgoingScale, 1.0, accuracy: 0.001)
            XCTAssertEqual(outStart.outgoingOpacity, 1.0, accuracy: 0.001)
            XCTAssertGreaterThan(outMid.focusRingOpacity, 0.5)
            XCTAssertLessThan(outMid.outgoingScale, 1.0)
            XCTAssertEqual(outEnd.incomingScale, 1.0, accuracy: 0.001)
            XCTAssertEqual(outEnd.incomingOffset.x, 0.0, accuracy: 0.01)
            XCTAssertEqual(outEnd.incomingOffset.y, 0.0, accuracy: 0.01)
            XCTAssertEqual(outEnd.incomingOpacity, 1.0, accuracy: 0.001)
            XCTAssertEqual(outEnd.outgoingOpacity, 0.0, accuracy: 0.001)
        }
    }

    @MainActor
    func testControllerTriggersTransitionsOnZoomStepsAndSyncAndSettlesToIdle() {
        let doc = makeNestedSheetDocument()
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: HeroZoomMorphTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let controller = CanvasInteractionController(
            document: doc,
            configuration: config,
            viewportSize: CGSize(width: 800, height: 600),
            contentsScale: 2.0
        )

        // Prime initial snapshot
        _ = controller.buildRenderScene(caretVisible: true)
        XCTAssertFalse(controller.isAnimatingHierarchyTransition)

        // 1. Zoom in via `zoomSteps` (wheel / pinch path)
        let zoomedIn = controller.zoomSteps(at: CGPoint(x: 200, y: 120), steps: 1, animated: true)
        XCTAssertTrue(zoomedIn)
        XCTAssertEqual(doc.doc.view, [1])
        XCTAssertTrue(controller.isAnimatingHierarchyTransition)
        XCTAssertEqual(controller.activeHierarchyTransition?.direction, .zoomIn)

        // Tick midway and then past completion
        let t0 = controller.activeHierarchyTransition!.startTime
        let dur = controller.activeHierarchyTransition!.duration
        XCTAssertTrue(controller.tickAnimation(at: t0 + dur * 0.5))
        XCTAssertTrue(controller.isAnimatingHierarchyTransition)
        XCTAssertTrue(controller.tickAnimation(at: t0 + dur + 0.05))
        XCTAssertFalse(controller.isAnimatingHierarchyTransition)
        _ = controller.buildRenderScene(caretVisible: true)

        // 2. Zoom out via external `document.zoom(-1)` + `syncDocumentAndConfiguration` (Menu/Toolbar/Breadcrumb path)
        XCTAssertTrue(doc.zoom(-1))
        XCTAssertEqual(doc.doc.view, [])
        controller.syncDocumentAndConfiguration(document: doc, configuration: config)
        XCTAssertTrue(controller.isAnimatingHierarchyTransition)
        XCTAssertEqual(controller.activeHierarchyTransition?.direction, .zoomOut)
        XCTAssertTrue(controller.isAnimatingLandingPulse)
        XCTAssertEqual(controller.landingPulse?.cellPath, [1])

        // Tick through both transition and post-landing highlight pulse until 0% idle!
        let tOut = controller.activeHierarchyTransition!.startTime
        XCTAssertTrue(controller.tickAnimation(at: tOut + dur * 0.5))
        XCTAssertTrue(controller.tickAnimation(at: tOut + dur + 0.05))
        XCTAssertFalse(controller.isAnimatingHierarchyTransition)
        // Landing pulse active right after zoom-out settles
        XCTAssertTrue(controller.isAnimatingLandingPulse)
        XCTAssertTrue(controller.tickAnimation(at: tOut + dur + 0.10))
        let midPulseScene = controller.buildRenderScene(caretVisible: true)
        XCTAssertNotNil(midPulseScene.landingPulseRect)
        XCTAssertGreaterThan(midPulseScene.landingPulseOpacity, 0.01)

        // After landing pulse finishes -> 0% idle!
        XCTAssertTrue(controller.tickAnimation(at: tOut + dur + 1.0))
        XCTAssertFalse(controller.isAnimatingLandingPulse)
        XCTAssertFalse(controller.isAnimatingHierarchyTransition)
        XCTAssertFalse(controller.isAnimatingCamera)

        // 3. Instant ("none") plugin triggers zero transition animation
        var instantConfig = config
        instantConfig.hierarchyTransitionPluginID = InstantTransitionPlugin.pluginID
        controller.syncDocumentAndConfiguration(document: doc, configuration: instantConfig)
        _ = controller.buildRenderScene(caretVisible: true)
        XCTAssertTrue(doc.zoom(1))
        controller.syncDocumentAndConfiguration(document: doc, configuration: instantConfig)
        XCTAssertFalse(controller.isAnimatingHierarchyTransition)
    }

    @MainActor
    func testMetalGPUTransitionCompositorRendersMidTransitionAndFocusRing() throws {
        let renderer = try TreeSheetsMetalRenderer()
        let doc = makeNestedSheetDocument()
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: HeroZoomMorphTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: doc,
            configuration: config
        )

        // Render initial overview frame (outgoing)
        let beforeImg = try canvas.renderOffscreenImage()
        XCTAssertEqual(beforeImg.width, Int(640 * canvas.layer!.contentsScale))

        // Zoom into cell [1] -> triggers live GPU Hero Zoom Morph transition
        XCTAssertTrue(doc.zoom(1))
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        XCTAssertTrue(canvas.controller.isAnimatingHierarchyTransition)

        // Advance to t = 0.5 and render mid-transition GPU frame
        let t0 = canvas.controller.activeHierarchyTransition!.startTime
        let dur = canvas.controller.activeHierarchyTransition!.duration
        canvas.stepDisplayLink(at: t0 + dur * 0.5)
        XCTAssertTrue(canvas.controller.isAnimatingHierarchyTransition)
        let midImg = try canvas.renderOffscreenImage()

        // Advance past completion and render settled incoming frame
        canvas.stepDisplayLink(at: t0 + dur + 0.05)
        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition)
        let afterImg = try canvas.renderOffscreenImage()

        // Pixel-verify that before != mid != after (genuine GPU compositing occurred!)
        let beforeHash = pixelChecksum(beforeImg)
        let midHash = pixelChecksum(midImg)
        let afterHash = pixelChecksum(afterImg)
        XCTAssertNotEqual(beforeHash, afterHash, "Zoomed-in scene must differ from overview scene")
        XCTAssertNotEqual(midHash, beforeHash, "Mid-transition GPU frame must differ from outgoing frame")
        XCTAssertNotEqual(midHash, afterHash, "Mid-transition GPU frame must differ from settled incoming frame")

        // Also directly exercise `renderer.renderTransitionOffscreen` for SpatialDepth zoomOut
        let spatial = SpatialDepthTransitionPlugin()
        let outScene = canvas.controller.buildRenderScene(caretVisible: false)
        XCTAssertTrue(doc.zoom(-1))
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        canvas.controller.cancelHierarchyTransition()
        let inScene = canvas.controller.buildRenderScene(caretVisible: false)
        let frame = spatial.evaluate(
            progress: 0.45,
            direction: .zoomOut,
            sourceRect: CGRect(x: 0, y: 0, width: 640, height: 480),
            targetRect: CGRect(x: 200, y: 80, width: 120, height: 60),
            viewportSize: CGSize(width: 640, height: 480)
        )
        let directTransitionImg = try renderer.renderTransitionOffscreen(
            outgoingScene: outScene,
            incomingScene: inScene,
            frame: frame,
            direction: .zoomOut
        )
        XCTAssertEqual(directTransitionImg.width, beforeImg.width)
        XCTAssertEqual(directTransitionImg.height, beforeImg.height)
    }

    @MainActor
    func testSpatialGatherNeighborDispersionAndInwardGatheringGPU() throws {
        let vp = CGSize(width: 640, height: 480)
        let heroCell = CGRect(x: 240, y: 150, width: 140, height: 80)
        let fullView = CGRect(x: 16, y: 16, width: 608, height: 448)
        let plugin = SpatialGatherTransitionPlugin()

        // 1. Verify mathematically exact boundary identity on Zoom In (`t=0` intact parent, `t=1` intact child)
        let in0 = plugin.evaluate(progress: 0.0, direction: .zoomIn, sourceRect: heroCell, targetRect: fullView, viewportSize: vp)
        let inMid = plugin.evaluate(progress: 0.35, direction: .zoomIn, sourceRect: heroCell, targetRect: fullView, viewportSize: vp)
        let in1 = plugin.evaluate(progress: 1.0, direction: .zoomIn, sourceRect: heroCell, targetRect: fullView, viewportSize: vp)

        let gIn0 = try XCTUnwrap(in0.spatialGather)
        let gInMid = try XCTUnwrap(inMid.spatialGather)
        let gIn1 = try XCTUnwrap(in1.spatialGather)

        XCTAssertEqual(gIn0.disperse, 0.0, accuracy: 0.001)
        XCTAssertEqual(gIn0.neighborGap, 0.0, accuracy: 0.001)
        XCTAssertEqual(gIn0.neighborBlurRadius, 0.0, accuracy: 0.001)
        XCTAssertEqual(gIn0.neighborOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(gIn0.heroChildMix, 0.0, accuracy: 0.001)

        XCTAssertGreaterThan(gInMid.neighborGap, 15.0, "Neighbors must visibly push outward during zoom-in")
        XCTAssertGreaterThan(gInMid.neighborBlurRadius, 2.0, "Retreating neighbors must softly blur")
        XCTAssertGreaterThan(gInMid.cardShadowOpacity, 0.05)

        XCTAssertEqual(gIn1.disperse, 1.0, accuracy: 0.001)
        XCTAssertEqual(gIn1.neighborOpacity, 0.0, accuracy: 0.001)
        XCTAssertEqual(gIn1.heroChildMix, 1.0, accuracy: 0.001)
        XCTAssertEqual(gIn1.cardShadowOpacity, 0.0, accuracy: 0.001)

        // 2. Verify Zoom Out exact physical mirror (`t=0` intact child, `t=0.35` neighbors gliding inward, `t=1` intact parent)
        let out0 = plugin.evaluate(progress: 0.0, direction: .zoomOut, sourceRect: fullView, targetRect: heroCell, viewportSize: vp)
        let outMid = plugin.evaluate(progress: 0.35, direction: .zoomOut, sourceRect: fullView, targetRect: heroCell, viewportSize: vp)
        let out1 = plugin.evaluate(progress: 1.0, direction: .zoomOut, sourceRect: fullView, targetRect: heroCell, viewportSize: vp)

        let gOut0 = try XCTUnwrap(out0.spatialGather)
        let gOutMid = try XCTUnwrap(outMid.spatialGather)
        let gOut1 = try XCTUnwrap(out1.spatialGather)

        XCTAssertEqual(gOut0.disperse, 1.0, accuracy: 0.001)
        XCTAssertEqual(gOut0.neighborOpacity, 0.0, accuracy: 0.001)
        XCTAssertEqual(gOut0.heroChildMix, 1.0, accuracy: 0.001)

        XCTAssertGreaterThan(gOutMid.neighborGap, 8.0, "Converging neighbors still closing gap around shrinking cell")
        XCTAssertGreaterThan(gOutMid.neighborOpacity, 0.5, "Converging neighbors must be clearly visible gliding inward")
        XCTAssertGreaterThan(gOutMid.neighborBlurRadius, 0.5)

        XCTAssertEqual(gOut1.disperse, 0.0, accuracy: 0.001)
        XCTAssertEqual(gOut1.neighborGap, 0.0, accuracy: 0.001)
        XCTAssertEqual(gOut1.neighborBlurRadius, 0.0, accuracy: 0.001)
        XCTAssertEqual(gOut1.neighborOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(gOut1.heroChildMix, 0.0, accuracy: 0.001)

        // 3. Real Apple Silicon GPU rendering of both Zoom In (disperse) and Zoom Out (gather)
        let doc = makeNestedSheetDocument()
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(origin: .zero, size: vp),
            document: doc,
            configuration: config
        )
        let overviewImg = try canvas.renderOffscreenImage()

        // Zoom In
        XCTAssertTrue(doc.zoom(1))
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        let inTrans = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        XCTAssertEqual(inTrans.pluginID, SpatialGatherTransitionPlugin.pluginID)
        canvas.stepDisplayLink(at: inTrans.startTime + inTrans.duration * 0.35)
        let disperseImg = try canvas.renderOffscreenImage()
        canvas.stepDisplayLink(at: inTrans.startTime + inTrans.duration + 0.05)
        let deepImg = try canvas.renderOffscreenImage()

        let hOverview = pixelChecksum(overviewImg)
        let hDisperse = pixelChecksum(disperseImg)
        let hDeep = pixelChecksum(deepImg)
        XCTAssertNotEqual(hOverview, hDeep)
        XCTAssertNotEqual(hDisperse, hOverview)
        XCTAssertNotEqual(hDisperse, hDeep)

        // Zoom Out
        XCTAssertTrue(doc.zoom(-1))
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        let outTrans = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        XCTAssertEqual(outTrans.direction, .zoomOut)
        canvas.stepDisplayLink(at: outTrans.startTime + outTrans.duration * 0.35)
        let gatherImg = try canvas.renderOffscreenImage()
        canvas.stepDisplayLink(at: outTrans.startTime + outTrans.duration + 0.90)
        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition)
        XCTAssertFalse(canvas.controller.isAnimatingLandingPulse)

        let hGather = pixelChecksum(gatherImg)
        XCTAssertNotEqual(hGather, hOverview)
        XCTAssertNotEqual(hGather, hDeep)
    }

    private func pixelChecksum(_ image: CGImage) -> UInt64 {
        let w = image.width
        let h = image.height
        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 0, count: bytesPerRow * h)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return 0
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var hash: UInt64 = 1469598103934665603
        for b in buf {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return hash
    }
}
