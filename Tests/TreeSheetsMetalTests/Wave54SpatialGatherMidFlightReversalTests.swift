import AppKit
import CoreGraphics
import Metal
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 54 120Hz Metal GPU `SpatialGatherTransitionPlugin` Mid-Flight Reversal Continuity & Stress Verification:
/// - Case A: Zoom In (`L0 -> L1`) interrupted at `t = 0.45` by Zoom Out (`L1 -> L0`)
/// - Case B: `VIEWBACK` (`L2 -> L1`) interrupted at `t = 0.35` by `VIEWFORWARD` (`L1 -> L2`)
/// - Case C: Rapid lateral sibling jump reversal (`col 0 -> col 1`, mid-flight jump back `col 1 -> col 0`)
/// - Stress burst: 10 rapid back-to-back mid-flight reversals on real Apple Silicon Metal GPU
/// Verifies fresh tokens, live outgoing scene capture, finite non-NaN uniforms, non-blank RGBA GPU pixel output,
/// clean `t >= 1.0` settle, `landingPulse` completion, `needsDisplayLink == false` 0% idle stop, and
/// pixel-identical steady-state final frame with zero ghosting.
final class Wave54SpatialGatherMidFlightReversalTests: XCTestCase {

    // MARK: - Helpers

    /// Builds a rich multi-level sheet with distinct colored cells across siblings and 3 hierarchy depths:
    /// - L0 (`[]`): 2x2 grid:
    ///   - `[0]` "Alpha Wing" (warm gold) -> 2x1 subgrid `[0, 0]`, `[0, 1]`
    ///   - `[1]` "Beta Wing" (sky blue) -> 2x1 subgrid where `[1, 0]` has a 2x1 L2 subgrid `[1, 0, 0]`, `[1, 0, 1]`
    ///   - `[2]` "Gamma Note" (mint green)
    ///   - `[3]` "Delta Archive" (rose pink)
    private func makeMultiLevelColorSheet() -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.widths = [180, 180]

        sheet.root.grid?.cells[0].text = "Alpha Wing"
        sheet.root.grid?.cells[0].background = 0xD4F0FF
        var alphaSub = try! Grid(cols: 2, rows: 1)
        alphaSub.widths = [120, 120]
        alphaSub.cells[0].text = "Alpha Child 1"
        alphaSub.cells[0].background = 0xE6F7FF
        alphaSub.cells[1].text = "Alpha Child 2"
        alphaSub.cells[1].background = 0xFFE8D6
        sheet.root.grid?.cells[0].grid = alphaSub

        sheet.root.grid?.cells[1].text = "Beta Wing"
        sheet.root.grid?.cells[1].background = 0xFFE6CC
        var betaDeepSub = try! Grid(cols: 2, rows: 1)
        betaDeepSub.widths = [120, 120]
        betaDeepSub.cells[0].text = "L2 Deep Core A"
        betaDeepSub.cells[0].background = 0xD8F8E1
        betaDeepSub.cells[1].text = "L2 Deep Core B"
        betaDeepSub.cells[1].background = 0xF5D8FF
        var betaSub = try! Grid(cols: 2, rows: 1)
        betaSub.widths = [130, 130]
        betaSub.cells[0].text = "Beta Branch L1"
        betaSub.cells[0].background = 0xDCF2FF
        betaSub.cells[0].grid = betaDeepSub
        betaSub.cells[1].text = "Beta Peer L1"
        betaSub.cells[1].background = 0xFFF3D1
        sheet.root.grid?.cells[1].grid = betaSub

        sheet.root.grid?.cells[2].text = "Gamma Note"
        sheet.root.grid?.cells[2].background = 0xE2F7E2
        sheet.root.grid?.cells[3].text = "Delta Archive"
        sheet.root.grid?.cells[3].background = 0xFDE2E4

        sheet.selection = GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1)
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

    /// Asserts that `image` has valid dimensions, opaque alpha, and non-blank visual content (multiple distinct RGB colors).
    private func assertNonBlankGPUFrame(_ image: CGImage, label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(image.width, 0, "\(label): width must be > 0", file: file, line: line)
        XCTAssertGreaterThan(image.height, 0, "\(label): height must be > 0", file: file, line: line)
        let pixels = extractRGBA(image)
        XCTAssertFalse(pixels.isEmpty, "\(label): pixel buffer must not be empty", file: file, line: line)

        var distinctRGB = Set<UInt32>()
        var opaqueCount = 0
        let stridePixels = max(1, (image.width * image.height) / 4096)
        let totalPixels = image.width * image.height
        var i = 0
        while i < totalPixels {
            let idx = i * 4
            let r = UInt32(pixels[idx])
            let g = UInt32(pixels[idx + 1])
            let b = UInt32(pixels[idx + 2])
            let a = pixels[idx + 3]
            if a == 255 {
                opaqueCount += 1
            }
            distinctRGB.insert((r << 16) | (g << 8) | b)
            i += stridePixels
        }
        XCTAssertGreaterThan(opaqueCount, 0, "\(label): expected opaque GPU output pixels", file: file, line: line)
        XCTAssertGreaterThanOrEqual(
            distinctRGB.count,
            3,
            "\(label): GPU transition frame appears blank/monochrome (distinct RGB count = \(distinctRGB.count))",
            file: file,
            line: line
        )
    }

    /// Verifies that every scalar and rect field in `HierarchyTransitionFrame` (and optional `SpatialGatherParameters`)
    /// is finite and free of NaN/Inf.
    private func assertFiniteFrame(
        _ frame: HierarchyTransitionFrame,
        expectSpatialGather: Bool,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(frame.progress.isFinite && frame.progress >= 0.0 && frame.progress <= 1.0, "\(label): progress invalid", file: file, line: line)
        XCTAssertTrue(frame.easedProgress.isFinite && frame.easedProgress >= 0.0 && frame.easedProgress <= 1.0, "\(label): easedProgress invalid", file: file, line: line)
        XCTAssertTrue(frame.outgoingScale.isFinite && frame.outgoingScale > 0, "\(label): outgoingScale invalid", file: file, line: line)
        XCTAssertTrue(frame.outgoingOffset.x.isFinite && frame.outgoingOffset.y.isFinite, "\(label): outgoingOffset invalid", file: file, line: line)
        XCTAssertTrue(frame.outgoingOpacity.isFinite, "\(label): outgoingOpacity invalid", file: file, line: line)
        XCTAssertTrue(frame.outgoingDim.isFinite, "\(label): outgoingDim invalid", file: file, line: line)
        XCTAssertTrue(frame.incomingScale.isFinite && frame.incomingScale > 0, "\(label): incomingScale invalid", file: file, line: line)
        XCTAssertTrue(frame.incomingOffset.x.isFinite && frame.incomingOffset.y.isFinite, "\(label): incomingOffset invalid", file: file, line: line)
        XCTAssertTrue(frame.incomingOpacity.isFinite, "\(label): incomingOpacity invalid", file: file, line: line)
        XCTAssertTrue(
            frame.focusRingRect.origin.x.isFinite
                && frame.focusRingRect.origin.y.isFinite
                && frame.focusRingRect.width.isFinite && frame.focusRingRect.width > 0
                && frame.focusRingRect.height.isFinite && frame.focusRingRect.height > 0,
            "\(label): focusRingRect invalid (\(frame.focusRingRect))",
            file: file,
            line: line
        )
        XCTAssertTrue(frame.focusRingOpacity.isFinite, "\(label): focusRingOpacity invalid", file: file, line: line)

        if expectSpatialGather {
            guard let sg = frame.spatialGather else {
                XCTFail("\(label): expected SpatialGatherParameters on default SpatialGatherTransitionPlugin", file: file, line: line)
                return
            }
            XCTAssertTrue(sg.disperse.isFinite && sg.disperse >= 0.0 && sg.disperse <= 1.0, "\(label): disperse invalid", file: file, line: line)
            XCTAssertTrue(sg.neighborGap.isFinite && sg.neighborGap >= 0.0, "\(label): neighborGap invalid", file: file, line: line)
            XCTAssertTrue(sg.neighborSpreadScale.isFinite && sg.neighborSpreadScale >= 0.0, "\(label): neighborSpreadScale invalid", file: file, line: line)
            XCTAssertTrue(sg.neighborBlurRadius.isFinite && sg.neighborBlurRadius >= 0.0, "\(label): neighborBlurRadius invalid", file: file, line: line)
            XCTAssertTrue(sg.neighborOpacity.isFinite && sg.neighborOpacity >= 0.0 && sg.neighborOpacity <= 1.0, "\(label): neighborOpacity invalid", file: file, line: line)
            XCTAssertTrue(sg.heroChildMix.isFinite && sg.heroChildMix >= 0.0 && sg.heroChildMix <= 1.0, "\(label): heroChildMix invalid", file: file, line: line)
            XCTAssertTrue(sg.cardShadowOpacity.isFinite && sg.cardShadowOpacity >= 0.0, "\(label): cardShadowOpacity invalid", file: file, line: line)
            XCTAssertTrue(sg.cardCornerRadius.isFinite && sg.cardCornerRadius >= 0.0, "\(label): cardCornerRadius invalid", file: file, line: line)
            for rect in [sg.parentHeroRect, sg.childContentRect, sg.heroBoxRect] {
                XCTAssertTrue(
                    rect.origin.x.isFinite && rect.origin.y.isFinite
                        && rect.width.isFinite && rect.width > 0
                        && rect.height.isFinite && rect.height > 0,
                    "\(label): SpatialGather rect invalid (\(rect))",
                    file: file,
                    line: line
                )
            }
        }
    }

    @MainActor
    private func settleCompletely(canvas: MetalCanvasView, from startTime: CFTimeInterval) {
        // Advance well past transition duration + landingPulse duration so both complete cleanly.
        canvas.stepDisplayLink(at: startTime + 1.2)
        canvas.stepDisplayLink(at: startTime + 2.5)
    }

    // MARK: - Case A: Zoom In (`L0 -> L1`) Interrupted at `t = 0.45` by Zoom Out (`L1 -> L0`)

    @MainActor
    func testCaseA_ZoomInInterruptedMidFlightByZoomOutOnRealMetalGPU() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal GPU device available")
        }
        let doc = makeMultiLevelColorSheet()
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: doc,
            configuration: config
        )

        // Prime steady-state L0 (`[]`)
        let initialL0Img = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(initialL0Img, label: "CaseA.initialL0")
        XCTAssertFalse(canvas.controller.needsDisplayLink)
        XCTAssertFalse(canvas.isDisplayLinkActive)

        // Step 1: Zoom In L0 ([]) -> L1 ([1]) using default SpatialGatherTransitionPlugin
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [1])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)

        let tIn = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "L0 -> L1 must start transition")
        XCTAssertEqual(tIn.pluginID, SpatialGatherTransitionPlugin.pluginID)
        XCTAssertEqual(tIn.direction, .zoomIn)
        XCTAssertEqual(tIn.fromView, [])
        XCTAssertEqual(tIn.toView, [1])
        XCTAssertTrue(canvas.controller.needsDisplayLink)

        // Advance to midpoint t = 0.45 and render real Metal GPU composite frame
        canvas.stepDisplayLink(at: tIn.startTime + tIn.duration * 0.45)
        let tInMid = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        assertFiniteFrame(tInMid.currentFrame, expectSpatialGather: true, label: "CaseA.zoomIn.t0.45")
        let midZoomInImg = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(midZoomInImg, label: "CaseA.zoomIn.t0.45")

        // Step 2 (MID-FLIGHT REVERSAL at t = 0.45): Immediately reverse with Zoom Out L1 ([1]) -> L0 ([])!
        XCTAssertTrue(doc.zoom(-1))
        XCTAssertEqual(doc.doc.view, [])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)

        let tOut = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Mid-flight Zoom Out reversal must start fresh transition")
        XCTAssertNotEqual(tOut.token, tIn.token, "Reversal must issue a fresh UUID token")
        XCTAssertEqual(tOut.pluginID, SpatialGatherTransitionPlugin.pluginID)
        XCTAssertEqual(tOut.direction, .zoomOut)
        XCTAssertEqual(tOut.fromView, [1])
        XCTAssertEqual(tOut.toView, [])
        XCTAssertEqual(tOut.outgoingScene.sheet.view, [1], "Reversal must capture live L1 outgoing scene (never stale L0 snapshot)")
        XCTAssertTrue(canvas.controller.needsDisplayLink)

        // Step through mid-flight reversal frames on real Apple Silicon Metal GPU
        for frac in [0.0, 0.25, 0.50, 0.78] {
            canvas.stepDisplayLink(at: tOut.startTime + tOut.duration * frac)
            let active = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
            assertFiniteFrame(active.currentFrame, expectSpatialGather: true, label: "CaseA.zoomOut.t\(frac)")
            let gpuImg = try canvas.renderOffscreenImage()
            assertNonBlankGPUFrame(gpuImg, label: "CaseA.zoomOut.t\(frac)")
        }

        // Step past t >= 1.0 and landingPulse completion
        settleCompletely(canvas: canvas, from: tOut.startTime)
        XCTAssertNil(canvas.controller.activeHierarchyTransition, "Transition must clear cleanly at t >= 1.0")
        XCTAssertNil(canvas.controller.landingPulse, "Landing pulse must finish cleanly")
        XCTAssertFalse(canvas.controller.needsDisplayLink, "DisplayLink demand must drop to idle (false)")
        XCTAssertFalse(canvas.isDisplayLinkActive, "CADisplayLink must return to 0% idle")

        // Final frame MUST match steady-state rendering pixel-for-pixel with zero ghosting!
        let settledImg = try canvas.renderOffscreenImage()
        let steadyScene = canvas.controller.buildRenderScene(caretVisible: true)
        let renderer = try XCTUnwrap(canvas.renderer)
        let referenceSteadyImg = try renderer.renderOffscreen(scene: steadyScene)
        XCTAssertEqual(
            pixelChecksum(settledImg),
            pixelChecksum(referenceSteadyImg),
            "Settled post-reversal frame must match steady-state Metal render identically (zero ghosting)"
        )
    }

    // MARK: - Case B: `VIEWBACK` (`L2 -> L1`) Interrupted at `t = 0.35` by `VIEWFORWARD` (`L1 -> L2`)

    @MainActor
    func testCaseB_ViewBackInterruptedMidFlightByViewForwardOnRealMetalGPU() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal GPU device available")
        }
        let doc = makeMultiLevelColorSheet()
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: doc,
            configuration: config
        )

        // Navigate L0 -> L1 ([1]) -> L2 ([1, 0]) and settle cleanly at L2
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [1])
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [1, 0])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        settleCompletely(canvas: canvas, from: CACurrentMediaTime() + 1.0)
        let settledL2Prime = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(settledL2Prime, label: "CaseB.initialL2")
        XCTAssertFalse(canvas.controller.needsDisplayLink)

        // Step 1: VIEWBACK (`L2 [1, 0] -> L1 [1]`)
        XCTAssertTrue(doc.navigateViewBack())
        XCTAssertEqual(doc.doc.view, [1])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)

        let tBack = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "VIEWBACK L2 -> L1 must start transition")
        XCTAssertEqual(tBack.direction, .zoomOut)
        XCTAssertEqual(tBack.fromView, [1, 0])
        XCTAssertEqual(tBack.toView, [1])
        XCTAssertNil(canvas.controller.landingPulse, "Highlight 3 disables the blinking blue landingPulse overlay on Zoom Out")

        // Advance to t = 0.35 and verify GPU frame
        canvas.stepDisplayLink(at: tBack.startTime + tBack.duration * 0.35)
        let tBackMid = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        assertFiniteFrame(tBackMid.currentFrame, expectSpatialGather: true, label: "CaseB.viewBack.t0.35")
        let backMidImg = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(backMidImg, label: "CaseB.viewBack.t0.35")

        // Step 2 (MID-FLIGHT REVERSAL at t = 0.35): Immediately reverse with VIEWFORWARD (`L1 [1] -> L2 [1, 0]`)!
        XCTAssertTrue(doc.navigateViewForward())
        XCTAssertEqual(doc.doc.view, [1, 0])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)

        let tFwd = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Mid-flight VIEWFORWARD must start fresh transition")
        XCTAssertNotEqual(tFwd.token, tBack.token, "VIEWFORWARD reversal must allocate a fresh UUID token")
        XCTAssertEqual(tFwd.direction, .zoomIn)
        XCTAssertEqual(tFwd.fromView, [1])
        XCTAssertEqual(tFwd.toView, [1, 0])
        XCTAssertEqual(tFwd.outgoingScene.sheet.view, [1], "VIEWFORWARD must capture live L1 outgoing scene")
        XCTAssertNil(canvas.controller.landingPulse, "Interrupted zoom-out landing pulse must clear cleanly on zoom-in reversal")

        for frac in [0.0, 0.35, 0.70] {
            canvas.stepDisplayLink(at: tFwd.startTime + tFwd.duration * frac)
            let active = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
            assertFiniteFrame(active.currentFrame, expectSpatialGather: true, label: "CaseB.viewForward.t\(frac)")
            let gpuImg = try canvas.renderOffscreenImage()
            assertNonBlankGPUFrame(gpuImg, label: "CaseB.viewForward.t\(frac)")
        }

        // Settle past t >= 1.0 -> idle & pixel-identical to steady-state L2
        settleCompletely(canvas: canvas, from: tFwd.startTime)
        XCTAssertNil(canvas.controller.activeHierarchyTransition)
        XCTAssertNil(canvas.controller.landingPulse)
        XCTAssertFalse(canvas.controller.needsDisplayLink)
        XCTAssertFalse(canvas.isDisplayLinkActive)

        let settledL2Img = try canvas.renderOffscreenImage()
        let steadyL2Scene = canvas.controller.buildRenderScene(caretVisible: true)
        let renderer = try XCTUnwrap(canvas.renderer)
        let refL2Img = try renderer.renderOffscreen(scene: steadyL2Scene)
        XCTAssertEqual(pixelChecksum(settledL2Img), pixelChecksum(refL2Img), "Settled L2 frame must match steady-state identically")
    }

    // MARK: - Case C: Rapid Lateral Sibling Jump Reversal (`col 0 -> col 1`, mid-flight `col 1 -> col 0`)

    @MainActor
    func testCaseC_LateralSiblingMidFlightReversalOnRealMetalGPU() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal GPU device available")
        }
        let doc = makeMultiLevelColorSheet()
        // Start focused on sibling col 0 (`[0]`, "Alpha Wing")
        doc.doc.view = [0]
        doc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))

        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: doc,
            configuration: config
        )

        let initialCol0Img = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(initialCol0Img, label: "CaseC.initialCol0")
        XCTAssertFalse(canvas.controller.needsDisplayLink)

        // Step 1: Lateral jump col 0 (`[0]`) -> col 1 (`[1]`)
        doc.doc.view = [1]
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)

        let tRight = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Lateral col 0 -> col 1 must start transition")
        XCTAssertEqual(tRight.direction, .lateral)
        XCTAssertEqual(tRight.fromView, [0])
        XCTAssertEqual(tRight.toView, [1])
        XCTAssertGreaterThan(tRight.lateralDirection.x, 0.5, "Moving col 0 -> col 1 must glide rightward (+x)")

        // Advance mid-flight (t = 0.40) and render GPU composite
        canvas.stepDisplayLink(at: tRight.startTime + tRight.duration * 0.40)
        let tRightMid = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        assertFiniteFrame(tRightMid.currentFrame, expectSpatialGather: false, label: "CaseC.lateralRight.t0.40")
        let rightMidImg = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(rightMidImg, label: "CaseC.lateralRight.t0.40")

        // Step 2 (MID-FLIGHT REVERSAL): Immediately jump back col 1 (`[1]`) -> col 0 (`[0]`)!
        doc.doc.view = [0]
        doc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)

        let tLeft = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Mid-flight lateral reversal must start fresh transition")
        XCTAssertNotEqual(tLeft.token, tRight.token, "Lateral reversal must allocate a fresh UUID token")
        XCTAssertEqual(tLeft.direction, .lateral)
        XCTAssertEqual(tLeft.fromView, [1])
        XCTAssertEqual(tLeft.toView, [0])
        XCTAssertLessThan(tLeft.lateralDirection.x, -0.5, "Reversing col 1 -> col 0 must glide leftward (-x)")
        XCTAssertEqual(tLeft.outgoingScene.sheet.view, [1], "Lateral reversal must capture live col 1 outgoing scene")

        for frac in [0.0, 0.25, 0.55, 0.85] {
            canvas.stepDisplayLink(at: tLeft.startTime + tLeft.duration * frac)
            let active = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
            assertFiniteFrame(active.currentFrame, expectSpatialGather: false, label: "CaseC.lateralLeft.t\(frac)")
            let gpuImg = try canvas.renderOffscreenImage()
            assertNonBlankGPUFrame(gpuImg, label: "CaseC.lateralLeft.t\(frac)")
        }

        // Settle cleanly to idle & verify zero ghosting
        settleCompletely(canvas: canvas, from: tLeft.startTime)
        XCTAssertNil(canvas.controller.activeHierarchyTransition)
        XCTAssertNil(canvas.controller.landingPulse)
        XCTAssertFalse(canvas.controller.needsDisplayLink)
        XCTAssertFalse(canvas.isDisplayLinkActive)

        let settledCol0Img = try canvas.renderOffscreenImage()
        let steadyCol0Scene = canvas.controller.buildRenderScene(caretVisible: true)
        let renderer = try XCTUnwrap(canvas.renderer)
        let refCol0Img = try renderer.renderOffscreen(scene: steadyCol0Scene)
        XCTAssertEqual(pixelChecksum(settledCol0Img), pixelChecksum(refCol0Img), "Settled col 0 frame must match steady-state identically")
    }

    // MARK: - Stress Burst: 10 Rapid Back-to-Back Mid-Flight Reversals on Real Metal GPU

    @MainActor
    func testRapidTenStepMidFlightReversalStressBurstOnRealMetalGPU() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal GPU device available")
        }
        let doc = makeMultiLevelColorSheet()
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: doc,
            configuration: config
        )

        _ = try canvas.renderOffscreenImage()

        var seenTokens = Set<UUID>()
        var lastStartTime = CACurrentMediaTime()

        for step in 0..<10 {
            let goingIn = (step % 2 == 0)
            if goingIn {
                doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
                XCTAssertTrue(doc.zoom(1))
                XCTAssertEqual(doc.doc.view, [1])
            } else {
                XCTAssertTrue(doc.zoom(-1))
                XCTAssertEqual(doc.doc.view, [])
            }
            canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)

            let active = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Stress step \(step) must start transition")
            XCTAssertTrue(seenTokens.insert(active.token).inserted, "Stress step \(step) must produce a unique token")
            XCTAssertEqual(active.direction, goingIn ? .zoomIn : .zoomOut)
            lastStartTime = active.startTime

            let frac = 0.20 + Double(step % 4) * 0.12
            canvas.stepDisplayLink(at: active.startTime + active.duration * frac)
            let mid = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
            assertFiniteFrame(mid.currentFrame, expectSpatialGather: true, label: "Stress.step\(step)")
            let img = try canvas.renderOffscreenImage()
            assertNonBlankGPUFrame(img, label: "Stress.step\(step)")
        }

        XCTAssertEqual(seenTokens.count, 10)
        settleCompletely(canvas: canvas, from: lastStartTime)
        XCTAssertNil(canvas.controller.activeHierarchyTransition)
        XCTAssertNil(canvas.controller.landingPulse)
        XCTAssertFalse(canvas.controller.needsDisplayLink)
        XCTAssertFalse(canvas.isDisplayLinkActive)

        let finalImg = try canvas.renderOffscreenImage()
        let steadyScene = canvas.controller.buildRenderScene(caretVisible: true)
        let renderer = try XCTUnwrap(canvas.renderer)
        let refImg = try renderer.renderOffscreen(scene: steadyScene)
        XCTAssertEqual(pixelChecksum(finalImg), pixelChecksum(refImg))
    }
}
