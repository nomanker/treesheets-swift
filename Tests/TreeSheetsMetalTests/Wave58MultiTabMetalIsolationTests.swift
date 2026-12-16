import AppKit
import CoreGraphics
import Metal
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 58 120Hz Metal GPU Multi-Tab Transition Isolation, Gesture Accumulator Hygiene,
/// Bounded `savedViewports`, and GPU Texture Cache Pruning Tests.
final class Wave58MultiTabMetalIsolationTests: XCTestCase {

    // MARK: - Helpers

    private func makeSolidPNGPicture(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> TreeSheetsCore.Picture {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = r
            pixels[i + 1] = g
            pixels[i + 2] = b
            pixels[i + 3] = 255
        }
        let png = try TreeSheetsImageResampler.encode(
            try RGBAPixelBuffer(width: width, height: height, data: pixels),
            format: .png
        )
        return TreeSheetsCore.Picture(format: .png, scale: 1.0, bytes: png)
    }

    private func makeTabDocument(
        title: String,
        rootBG: UInt32,
        cellBG: UInt32,
        childBG: UInt32,
        imageRGB: (UInt8, UInt8, UInt8)
    ) throws -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.background = rootBG
        sheet.root.grid?.widths = [180, 180]
        let pic = try makeSolidPNGPicture(width: 48, height: 48, r: imageRGB.0, g: imageRGB.1, b: imageRGB.2)
        sheet.images = [pic]

        var sub = try Grid(cols: 2, rows: 1)
        sub.widths = [140, 140]
        sub.cells[0].text = "\(title) Child A"
        sub.cells[0].background = childBG
        sub.cells[0].image = 0
        sub.cells[1].text = "\(title) Child B"
        sub.cells[1].background = cellBG

        sheet.root.grid?.cells[0].text = "\(title) Hero"
        sheet.root.grid?.cells[0].background = cellBG
        sheet.root.grid?.cells[0].image = 0
        sheet.root.grid?.cells[0].grid = sub

        sheet.root.grid?.cells[1].text = "\(title) Wing"
        sheet.root.grid?.cells[1].background = childBG
        sheet.root.grid?.cells[2].text = "\(title) Notes"
        sheet.root.grid?.cells[2].background = cellBG
        sheet.root.grid?.cells[3].text = "\(title) Summary"
        sheet.root.grid?.cells[3].background = childBG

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

    // MARK: - 1. Multi-Tab Mid-Flight Spatial Gather Isolation, Gesture Reset & GPU Texture Pruning

    @MainActor
    func testMultiTabMidFlightTransitionIsolationGestureResetAndTexturePruningOnRealMetalGPU() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal GPU device available")
        }

        let docA = try makeTabDocument(
            title: "TabA",
            rootBG: 0xFFFFFF,
            cellBG: 0xFFE5CC,
            childBG: 0xCCE8FF,
            imageRGB: (230, 40, 40)
        )
        let docB = try makeTabDocument(
            title: "TabB",
            rootBG: 0xF4FBF4,
            cellBG: 0xD8F8E1,
            childBG: 0xFFE4EC,
            imageRGB: (35, 195, 70)
        )
        let docC = try makeTabDocument(
            title: "TabC",
            rootBG: 0xF5F4FF,
            cellBG: 0xE2DCFF,
            childBG: 0xFFF3CC,
            imageRGB: (45, 95, 235)
        )
        let docD = try makeTabDocument(
            title: "TabD",
            rootBG: 0xFFFDF0,
            cellBG: 0xFFF0B8,
            childBG: 0xD9F2F8,
            imageRGB: (235, 165, 25)
        )

        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: docA,
            configuration: config
        )

        // Prime Tab A L0 steady-state
        let frameA0 = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(frameA0, label: "TabA.L0")
        XCTAssertFalse(canvas.controller.needsDisplayLink)
        XCTAssertFalse(canvas.isDisplayLinkActive)

        // Start Spatial Gather & Disperse zoom-in transition on Tab A (L0 -> L1 `[0]`) and advance to t = 0.4
        XCTAssertTrue(docA.zoom(1))
        XCTAssertEqual(docA.doc.view, [0])
        canvas.applyHostUpdate(document: docA, configuration: config, delegate: nil)

        let transA = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Tab A zoom must start Spatial Gather transition")
        XCTAssertEqual(transA.pluginID, SpatialGatherTransitionPlugin.pluginID)
        XCTAssertTrue(canvas.controller.needsDisplayLink)

        canvas.stepDisplayLink(at: transA.startTime + transA.duration * 0.4)
        XCTAssertNotNil(canvas.controller.activeHierarchyTransition)
        let frameAMid = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(frameAMid, label: "TabA.midFlight.t0.4")

        // Accumulate partial sub-step wheelTicks (0.55) and pinchTicks (~0.55) on Tab A, plus a wheel status message
        let center = CGPoint(x: 320, y: 240)
        _ = canvas.controller.handleDOMWheel(deltaY: -55.0, deltaMode: 0, modifiers: [.command], at: center, animated: false)
        _ = canvas.controller.handleMagnify(magnification: 0.20, at: center, phase: .changed, animated: false)
        // Confirm Tab A did not cross 1.0 step yet
        XCTAssertEqual(docA.doc.view, [0])

        // Rapidly switch to Tab B WHILE Tab A transition is mid-flight at t = 0.4!
        canvas.applyHostUpdate(document: docB, configuration: config, delegate: nil)

        // Immediately verify ZERO cross-tab transition bleed & clean idle DisplayLink settle
        XCTAssertNil(canvas.controller.activeHierarchyTransition, "Switching to Tab B must immediately clear Tab A's mid-flight transition")
        XCTAssertNil(canvas.controller.landingPulse, "Switching to Tab B must clear landing pulse")
        XCTAssertFalse(canvas.controller.isAnimatingCamera, "Switching to Tab B must stop camera animation")
        XCTAssertFalse(canvas.controller.needsDisplayLink, "Tab switch must settle DisplayLink cleanly to idle")
        XCTAssertFalse(canvas.isDisplayLinkActive, "DisplayLink must stop on tab switch")
        XCTAssertNil(canvas.controller.lastWheelStatusMessage, "lastWheelStatusMessage must reset on document switch")

        // Verify ZERO gesture accumulator bleed: a 0.55 wheel tick on Tab B must NOT combine with Tab A's 0.55 to reach 1.10!
        let tabBWheel = canvas.controller.handleDOMWheel(deltaY: -55.0, deltaMode: 0, modifiers: [.command], at: center, animated: false)
        XCTAssertEqual(tabBWheel, .none, "Tab A wheelTicks must NOT bleed into Tab B")
        XCTAssertEqual(docB.doc.view, [], "Tab B must remain at L0 without spurious zoom from Tab A wheel accumulator")

        // Same check for pinchTicks: 0.20 + 0.20 would exceed log(1.4) = 0.3365 if Tab A's pinchTicks leaked!
        let tabBPinch = canvas.controller.handleMagnify(magnification: 0.20, at: center, phase: .changed, animated: false)
        XCTAssertFalse(tabBPinch, "Tab A pinchTicks must NOT bleed into Tab B")
        XCTAssertEqual(docB.doc.view, [])

        // Render Tab B steady-state frame (uploads Tab B's embedded GPU texture)
        let frameB0 = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(frameB0, label: "TabB.L0")
        XCTAssertNotEqual(pixelChecksum(frameB0), pixelChecksum(frameA0), "Tab B frame must be pixel-distinct from Tab A")

        // Zoom Tab B (starts Tab B's own Spatial Gather transition), advance mid-flight, then switch to Tab C!
        XCTAssertTrue(docB.zoom(1))
        XCTAssertEqual(docB.doc.view, [0])
        canvas.applyHostUpdate(document: docB, configuration: config, delegate: nil)
        let transB = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        XCTAssertEqual(transB.pluginID, SpatialGatherTransitionPlugin.pluginID)
        canvas.stepDisplayLink(at: transB.startTime + transB.duration * 0.35)
        let frameBMid = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(frameBMid, label: "TabB.midFlight.t0.35")

        // Switch mid-flight from Tab B -> Tab C
        canvas.applyHostUpdate(document: docC, configuration: config, delegate: nil)
        XCTAssertNil(canvas.controller.activeHierarchyTransition, "Tab B transition must not bleed into Tab C")
        XCTAssertFalse(canvas.controller.needsDisplayLink)
        let frameC0 = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(frameC0, label: "TabC.L0")

        // Switch to Tab D
        canvas.applyHostUpdate(document: docD, configuration: config, delegate: nil)
        XCTAssertNil(canvas.controller.activeHierarchyTransition)
        XCTAssertFalse(canvas.controller.needsDisplayLink)
        let frameD0 = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(frameD0, label: "TabD.L0")

        // Switch back to Tab A (which remained at view `[0]`)
        canvas.applyHostUpdate(document: docA, configuration: config, delegate: nil)
        XCTAssertNil(canvas.controller.activeHierarchyTransition, "Returning to Tab A must not resurrect cancelled mid-flight transition")
        XCTAssertFalse(canvas.controller.needsDisplayLink)
        let frameAReturn = try canvas.renderOffscreenImage()
        assertNonBlankGPUFrame(frameAReturn, label: "TabA.returnL1")

        // Confirm all 4 tabs produced distinct non-blank GPU RGBA frames
        let uniqueChecksums = Set([
            pixelChecksum(frameA0),
            pixelChecksum(frameB0),
            pixelChecksum(frameC0),
            pixelChecksum(frameD0),
            pixelChecksum(frameAReturn)
        ])
        XCTAssertEqual(uniqueChecksums.count, 5, "All 4 tabs and zoomed Tab A view must render distinct GPU RGBA frames")

        // Verify GPU texture cache pruning reclaims closed-tab textures cleanly!
        let renderer = try XCTUnwrap(canvas.renderer)
        let picAKey = TreeSheetsPictures.pictureName(docA.doc.images[0])
        let picBKey = TreeSheetsPictures.pictureName(docB.doc.images[0])
        let picCKey = TreeSheetsPictures.pictureName(docC.doc.images[0])
        let picDKey = TreeSheetsPictures.pictureName(docD.doc.images[0])

        XCTAssertTrue(renderer.imageCache.contains(key: picAKey))
        XCTAssertTrue(renderer.imageCache.contains(key: picBKey))
        XCTAssertTrue(renderer.imageCache.contains(key: picCKey))
        XCTAssertTrue(renderer.imageCache.contains(key: picDKey))
        XCTAssertGreaterThanOrEqual(renderer.imageCache.cachedCount, 4)

        // Simulate closing Tab C and Tab D: retain only Tab A & Tab B images
        let prunedCount = renderer.pruneImageCache(retaining: docA.doc.images + docB.doc.images)
        XCTAssertEqual(prunedCount, 2, "Closing Tab C & Tab D must reclaim exactly their 2 GPU textures")
        XCTAssertTrue(renderer.imageCache.contains(key: picAKey), "Live Tab A texture must be retained")
        XCTAssertTrue(renderer.imageCache.contains(key: picBKey), "Live Tab B texture must be retained")
        XCTAssertFalse(renderer.imageCache.contains(key: picCKey), "Closed Tab C texture must be evicted")
        XCTAssertFalse(renderer.imageCache.contains(key: picDKey), "Closed Tab D texture must be evicted")
    }

    // MARK: - 2. Strictly Bounded `savedViewports` Cap (<= 256 Across 300+ Unique View Visits)

    @MainActor
    func testSavedViewportsStrictlyBoundedAt256Across320UniqueVisits() {
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            animationsEnabled: false
        )
        let firstDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        let controller = CanvasInteractionController(
            document: firstDoc,
            configuration: config,
            viewportSize: CGSize(width: 640, height: 480)
        )

        let totalUniqueVisits = 320
        for i in 0..<totalUniqueVisits {
            var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
            sheet.root.grid?.cells[0].text = "Doc \(i)"
            let nextDoc = SheetDocument(doc: sheet)
            controller.syncDocumentAndConfiguration(document: nextDoc, configuration: config)
            XCTAssertLessThanOrEqual(
                controller.savedViewportCount,
                CanvasInteractionController.maxSavedViewportCount,
                "savedViewports must never exceed \(CanvasInteractionController.maxSavedViewportCount) (failed at visit \(i))"
            )
        }

        XCTAssertEqual(
            controller.savedViewportCount,
            CanvasInteractionController.maxSavedViewportCount,
            "After \(totalUniqueVisits) unique view visits, savedViewports must saturate cleanly at \(CanvasInteractionController.maxSavedViewportCount)"
        )
    }
}
