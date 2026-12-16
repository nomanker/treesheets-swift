import AppKit
import CoreGraphics
import Foundation
import Metal
import simd
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 56 Multi-Aspect & Multi-DPI 120Hz Metal GPU `Spatial Gather & Disperse` Audit + `COMMANDPALETTE` Shortcut Dispatch Tests:
/// 1. Full Apple Silicon Metal GPU matrix across 4 viewport geometries & DPI scales:
///    - Narrow portrait (`420×800 @ 2.0x`)
///    - Ultrawide (`2560×800 @ 2.0x`)
///    - Non-Retina 1x (`1024×768 @ 1.0x`)
///    - 3x HiDPI (`1200×900 @ 3.0x`)
///    PLUS corner hero cells: top-left `(0, 0)` and bottom-right `(cols-1, rows-1)`,
///    across `t = 0.0, 0.25, 0.5, 0.75, 1.0` for BOTH `.zoomIn` and `.zoomOut`, asserting:
///    - All `SpatialGatherParameters` & `TransitionCompositeUniforms` fields are finite (no NaN/Inf).
///    - Non-degenerate `heroBoxRect` intersecting viewport bounds cleanly.
///    - Exact `cardCornerRadius == 0.0` at `t = 0.0` and `t = 1.0` (zero corner notches).
///    - Real Metal GPU offscreen RGBA frames match exact scaled pixel dimensions, are non-blank,
///      show distinct mid-flight motion at `t = 0.25, 0.5, 0.75`, and hit exact `t = 0` / `t = 1` identity!
/// 2. `MetalCanvasView` shortcut dispatch verification:
///    - `⌘⌥⇧P` (`CTRL+ALT+SHIFT+P`) dispatches `"COMMANDPALETTE"`.
///    - `⌘⌥O` (`CTRL+ALT+O`) continues dispatching `"MARKCODE"` and `⌘⇧O` continues dispatching `"QUICKJUMP"`.
final class Wave56MultiDPISpatialGatherTests: XCTestCase {

    private struct RGBAStats {
        let width: Int
        let height: Int
        let checksum: UInt64
        let bytes: [UInt8]
        let distinctRGBCount: Int
        let minAlpha: UInt8
    }

    private func extractRGBA(_ image: CGImage) -> RGBAStats {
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
            return RGBAStats(width: w, height: h, checksum: 0, bytes: [], distinctRGBCount: 0, minAlpha: 0)
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var hash: UInt64 = 14695981039346656037
        var colors = Set<UInt32>()
        var minAlpha: UInt8 = 255
        let stridePixels = max(1, (w * h) / 16_384)
        var i = 0
        let totalPixels = w * h
        while i < totalPixels {
            let off = i * 4
            let r = buf[off]
            let g = buf[off + 1]
            let b = buf[off + 2]
            let a = buf[off + 3]
            if a < minAlpha { minAlpha = a }
            if colors.count < 32 {
                colors.insert((UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b))
            }
            hash ^= UInt64(r)
            hash &*= 1099511628211
            hash ^= UInt64(g)
            hash &*= 1099511628211
            hash ^= UInt64(b)
            hash &*= 1099511628211
            hash ^= UInt64(a)
            hash &*= 1099511628211
            i += stridePixels
        }
        return RGBAStats(width: w, height: h, checksum: hash, bytes: buf, distinctRGBCount: colors.count, minAlpha: minAlpha)
    }

    private func meanAbsChannelDiff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255.0 }
        var sum: Int64 = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            sum += Int64(abs(Int(a[i]) - Int(b[i])))
            sum += Int64(abs(Int(a[i + 1]) - Int(b[i + 1])))
            sum += Int64(abs(Int(a[i + 2]) - Int(b[i + 2])))
        }
        let channels = Double((a.count / 4) * 3)
        return Double(sum) / max(1.0, channels)
    }

    private func assertFinite(_ v: SIMD4<Float>, _ label: String) {
        XCTAssertTrue(v.x.isFinite && v.y.isFinite && v.z.isFinite && v.w.isFinite, "Non-finite SIMD4 in \(label): \(v)")
    }

    private func assertFiniteRect(_ r: CGRect, _ label: String) {
        XCTAssertTrue(
            r.origin.x.isFinite && r.origin.y.isFinite && r.width.isFinite && r.height.isFinite,
            "Non-finite rect in \(label): \(r)"
        )
    }

    // MARK: - 1. Multi-Aspect & Multi-DPI 120Hz Metal GPU Spatial Gather Matrix

    @MainActor
    func testMultiAspectAndMultiDPISpatialGatherMatrixOnMetalGPU() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal GPU available on host")
        }
        XCTAssertEqual(HierarchyTransitionRegistry.shared.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        let renderer = try TreeSheetsMetalRenderer()
        let plugin = SpatialGatherTransitionPlugin()

        // Build a vivid 3x3 parent grid with rich corner hero subgrids at (0,0) [idx 0] and (2,2) [idx 8]
        var sheet = Sheet.makeEmpty(cols: 3, rows: 3)
        let cellColors: [UInt32] = [
            0xffd6d6, 0xfff3bf, 0xd0ebff,
            0xd3f9d8, 0xe5dbff, 0xffe8cc,
            0xc5f6fa, 0xffdeeb, 0xd8f5a2
        ]
        for idx in 0..<9 {
            sheet.root.grid?.cells[idx].text = "Cell \(idx)"
            sheet.root.grid?.cells[idx].background = cellColors[idx]
        }

        // Top-left corner (0,0) subgrid
        var topLeftSub = try Grid(cols: 2, rows: 2)
        topLeftSub.widths = [50, 50]
        topLeftSub.cells[0].text = "TL-A"
        topLeftSub.cells[0].background = 0xff8787
        topLeftSub.cells[1].text = "TL-B"
        topLeftSub.cells[1].background = 0x74c0fc
        topLeftSub.cells[2].text = "TL-C"
        topLeftSub.cells[2].background = 0x63e6be
        topLeftSub.cells[3].text = "TL-D"
        topLeftSub.cells[3].background = 0xffd43b
        sheet.root.grid?.cells[0].grid = topLeftSub

        // Bottom-right corner (2,2) subgrid
        var bottomRightSub = try Grid(cols: 2, rows: 2)
        bottomRightSub.widths = [50, 50]
        bottomRightSub.cells[0].text = "BR-A"
        bottomRightSub.cells[0].background = 0xb197fc
        bottomRightSub.cells[1].text = "BR-B"
        bottomRightSub.cells[1].background = 0xffa94d
        bottomRightSub.cells[2].text = "BR-C"
        bottomRightSub.cells[2].background = 0x69db7c
        bottomRightSub.cells[3].text = "BR-D"
        bottomRightSub.cells[3].background = 0x4dabf7
        sheet.root.grid?.cells[8].grid = bottomRightSub

        struct ViewportCase {
            let name: String
            let size: CGSize
            let scale: CGFloat
        }

        let viewports: [ViewportCase] = [
            ViewportCase(name: "Portrait-420x800@2x", size: CGSize(width: 420, height: 800), scale: 2.0),
            ViewportCase(name: "Ultrawide-2560x800@2x", size: CGSize(width: 2560, height: 800), scale: 2.0),
            ViewportCase(name: "NonRetina-1024x768@1x", size: CGSize(width: 1024, height: 768), scale: 1.0),
            ViewportCase(name: "HiDPI3x-1200x900@3x", size: CGSize(width: 1200, height: 900), scale: 3.0)
        ]

        let cornerTargets: [(name: String, path: CellPath)] = [
            ("TopLeft(0,0)", [0]),
            ("BottomRight(2,2)", [8])
        ]

        let sampleTimes: [Double] = [0.0, 0.25, 0.5, 0.75, 1.0]
        let viewOptions = ViewOptions()

        for vp in viewports {
            let vpRect = CGRect(origin: .zero, size: vp.size)

            // Build parent scene (`view = []`)
            var parentSheet = sheet
            parentSheet.view = []
            parentSheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
            let parentLayout = TreeSheetsLayout.layout(sheet: parentSheet, options: viewOptions)
            let parentCamera = CanvasCamera(panX: 16, panY: 16, zoom: 1.0)
            let parentScene = CanvasRenderScene(
                sheet: parentSheet,
                layoutRoot: parentLayout,
                options: viewOptions,
                viewportSize: vp.size,
                contentsScale: vp.scale,
                camera: parentCamera,
                canvasBackground: parentSheet.root.background,
                inverted: false
            )
            let parentDirectImg = try renderer.renderOffscreen(scene: parentScene)
            let parentDirect = extractRGBA(parentDirectImg)
            XCTAssertEqual(parentDirect.width, Int(ceil(vp.size.width * vp.scale)), "\(vp.name) parent pixel width")
            XCTAssertEqual(parentDirect.height, Int(ceil(vp.size.height * vp.scale)), "\(vp.name) parent pixel height")
            XCTAssertGreaterThan(parentDirect.distinctRGBCount, 3, "\(vp.name) parent direct render must not be blank")

            for corner in cornerTargets {
                let heroBoxDoc = try XCTUnwrap(TreeSheetsLayout.box(for: corner.path, in: parentLayout), "Missing box for \(corner.name)")
                let parentHeroRect = parentCamera.documentToScreen(heroBoxDoc.frame)

                var childSheet = sheet
                childSheet.view = corner.path
                childSheet.selection = GridSelection(grid: corner.path, x: 0, y: 0, w: 1, h: 1)
                let childLayout = TreeSheetsLayout.layout(sheet: childSheet, options: viewOptions)
                let childCamera = CanvasCamera(panX: 16, panY: 16, zoom: 1.0)
                let childScene = CanvasRenderScene(
                    sheet: childSheet,
                    layoutRoot: childLayout,
                    options: viewOptions,
                    viewportSize: vp.size,
                    contentsScale: vp.scale,
                    camera: childCamera,
                    canvasBackground: childSheet.root.background,
                    inverted: false
                )
                let childContentRect = childCamera.documentToScreen(childLayout.frame).intersection(vpRect)
                let childDirectImg = try renderer.renderOffscreen(scene: childScene)
                let childDirect = extractRGBA(childDirectImg)
                XCTAssertGreaterThan(childDirect.distinctRGBCount, 3, "\(vp.name) \(corner.name) child direct render must not be blank")

                for direction in [HierarchyTransitionDirection.zoomIn, .zoomOut] {
                    let outScene = (direction == .zoomIn) ? parentScene : childScene
                    let inScene = (direction == .zoomIn) ? childScene : parentScene
                    let srcRect = (direction == .zoomIn) ? parentHeroRect : childContentRect
                    let dstRect = (direction == .zoomIn) ? childContentRect : parentHeroRect
                    let caseLabel = "\(vp.name) \(corner.name) \(direction.rawValue)"

                    var frameStats: [Double: RGBAStats] = [:]

                    for t in sampleTimes {
                        let frame = plugin.evaluate(
                            progress: t,
                            direction: direction,
                            sourceRect: srcRect,
                            targetRect: dstRect,
                            viewportSize: vp.size
                        )
                        let gather = try XCTUnwrap(frame.spatialGather, "SpatialGather parameters missing for \(caseLabel) t=\(t)")
                        assertFiniteRect(gather.parentHeroRect, "\(caseLabel) parentHeroRect t=\(t)")
                        assertFiniteRect(gather.childContentRect, "\(caseLabel) childContentRect t=\(t)")
                        assertFiniteRect(gather.heroBoxRect, "\(caseLabel) heroBoxRect t=\(t)")
                        XCTAssertGreaterThanOrEqual(gather.heroBoxRect.width, 12.0, "\(caseLabel) degenerate heroBox width at t=\(t)")
                        XCTAssertGreaterThanOrEqual(gather.heroBoxRect.height, 12.0, "\(caseLabel) degenerate heroBox height at t=\(t)")
                        XCTAssertTrue(gather.heroBoxRect.intersects(vpRect), "\(caseLabel) heroBoxRect must intersect viewport at t=\(t)")

                        if t == 0.0 || t == 1.0 {
                            XCTAssertEqual(gather.cardCornerRadius, 0.0, accuracy: 1e-4, "\(caseLabel) cardCornerRadius must be 0 at boundary t=\(t)")
                        }

                        // Verify TransitionCompositeUniforms are all finite
                        let uniforms = TransitionCompositeUniforms(
                            viewportSize: vp.size,
                            contentsScale: vp.scale,
                            frame: frame,
                            incomingOnTop: direction != .zoomOut,
                            focusRingColor: SIMD4<Float>(0.08, 0.48, 0.96, 0.92),
                            backdropColor: SIMD4<Float>(1, 1, 1, 1)
                        )
                        assertFinite(uniforms.viewportAndFlags, "\(caseLabel) viewportAndFlags")
                        assertFinite(uniforms.outgoingTransform, "\(caseLabel) outgoingTransform")
                        assertFinite(uniforms.incomingTransform, "\(caseLabel) incomingTransform")
                        assertFinite(uniforms.focusRingRect, "\(caseLabel) focusRingRect")
                        assertFinite(uniforms.focusRingStyle, "\(caseLabel) focusRingStyle")
                        assertFinite(uniforms.parentHeroRect, "\(caseLabel) parentHeroRect")
                        assertFinite(uniforms.childContentRect, "\(caseLabel) childContentRect")
                        assertFinite(uniforms.heroBoxRect, "\(caseLabel) heroBoxRect")
                        assertFinite(uniforms.gatherMotion, "\(caseLabel) gatherMotion")
                        assertFinite(uniforms.gatherVisual, "\(caseLabel) gatherVisual")

                        let img = try renderer.renderTransitionOffscreen(
                            outgoingScene: outScene,
                            incomingScene: inScene,
                            frame: frame,
                            direction: direction,
                            plugin: plugin
                        )
                        let stats = extractRGBA(img)
                        XCTAssertEqual(stats.width, Int(ceil(vp.size.width * vp.scale)), "\(caseLabel) GPU width mismatch at t=\(t)")
                        XCTAssertEqual(stats.height, Int(ceil(vp.size.height * vp.scale)), "\(caseLabel) GPU height mismatch at t=\(t)")
                        XCTAssertGreaterThan(stats.distinctRGBCount, 2, "\(caseLabel) GPU frame blank at t=\(t)")
                        XCTAssertEqual(stats.minAlpha, 255, "\(caseLabel) GPU frame must be opaque at t=\(t)")
                        frameStats[t] = stats
                    }

                    // Verify distinct mid-flight GPU frames (`t = 0.25, 0.5, 0.75`)
                    let s0 = try XCTUnwrap(frameStats[0.0])
                    let s25 = try XCTUnwrap(frameStats[0.25])
                    let s50 = try XCTUnwrap(frameStats[0.5])
                    let s75 = try XCTUnwrap(frameStats[0.75])
                    let s100 = try XCTUnwrap(frameStats[1.0])

                    XCTAssertNotEqual(s25.checksum, s0.checksum, "\(caseLabel) t=0.25 must differ from t=0.0")
                    XCTAssertNotEqual(s50.checksum, s0.checksum, "\(caseLabel) t=0.50 must differ from t=0.0")
                    XCTAssertNotEqual(s50.checksum, s100.checksum, "\(caseLabel) t=0.50 must differ from t=1.0")
                    XCTAssertNotEqual(s75.checksum, s100.checksum, "\(caseLabel) t=0.75 must differ from t=1.0")
                    XCTAssertNotEqual(s25.checksum, s75.checksum, "\(caseLabel) t=0.25 must differ from t=0.75")

                    // Verify exact `t = 0.0` & `t = 1.0` identity against direct Metal offscreen renders
                    let expectedStart = (direction == .zoomIn) ? parentDirect : childDirect
                    let expectedEnd = (direction == .zoomIn) ? childDirect : parentDirect
                    let startDiff = meanAbsChannelDiff(s0.bytes, expectedStart.bytes)
                    let endDiff = meanAbsChannelDiff(s100.bytes, expectedEnd.bytes)
                    XCTAssertLessThan(startDiff, 1.5, "\(caseLabel) t=0.0 must match outgoing direct render (meanDiff=\(startDiff))")
                    XCTAssertLessThan(endDiff, 1.5, "\(caseLabel) t=1.0 must match incoming direct render (meanDiff=\(endDiff))")
                }
            }
        }
    }

    // MARK: - 2. MetalCanvasView `⌘⌥⇧P` Dispatch -> COMMANDPALETTE (with 0 collision on MARKCODE `⌘⌥O` & QUICKJUMP `⌘⇧O`)

    @MainActor
    private final class CommandPaletteSpyDelegate: MetalCanvasDelegate {
        var requestedCommands: [(id: String, recursive: Bool)] = []
        var handlesCanvasCommands: Bool { true }

        func canvas(_ document: SheetDocument, didRequestCommand commandID: String, recursive: Bool) {
            requestedCommands.append((commandID, recursive))
        }
    }

    @MainActor
    func testMetalCanvasViewCmdOptShiftPDispatchesCommandPaletteWithoutBreakingMarkCode() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = "sum"
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        let doc = SheetDocument(doc: sheet)

        var cfg = CanvasHostConfiguration()
        cfg.animationsEnabled = false

        let canvasView = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 320),
            document: doc,
            configuration: cfg
        )
        let spy = CommandPaletteSpyDelegate()
        canvasView.delegate = spy

        // 1. ⌘⌥⇧P -> COMMANDPALETTE (kVK_ANSI_P = 35)
        let cmdOptShiftP = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .option, .shift],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "∏",
                charactersIgnoringModifiers: "P",
                isARepeat: false,
                keyCode: 35 // kVK_ANSI_P
            )
        )
        canvasView.keyDown(with: cmdOptShiftP)

        // 2. ⌘⌥O -> MARKCODE (kVK_ANSI_O = 31) remains 100% untouched!
        let cmdOptO = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .option],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "ø",
                charactersIgnoringModifiers: "o",
                isARepeat: false,
                keyCode: 31 // kVK_ANSI_O
            )
        )
        canvasView.keyDown(with: cmdOptO)

        // 3. ⌘⇧O -> QUICKJUMP (kVK_ANSI_O = 31) remains 100% untouched!
        let cmdShiftO = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .shift],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "O",
                charactersIgnoringModifiers: "O",
                isARepeat: false,
                keyCode: 31 // kVK_ANSI_O
            )
        )
        canvasView.keyDown(with: cmdShiftO)

        XCTAssertEqual(spy.requestedCommands.map(\.id), ["COMMANDPALETTE", "MARKCODE", "QUICKJUMP"])
        XCTAssertEqual(spy.requestedCommands.map(\.recursive), [false, false, false])
    }
}
