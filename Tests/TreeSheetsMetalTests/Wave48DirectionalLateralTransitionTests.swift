import AppKit
import CoreGraphics
import Foundation
import simd
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 48 Metal GPU & Transition Plugin tests covering:
/// 1. Directional 120Hz `.lateral` slide-morph across `SpatialGatherTransitionPlugin`,
///    `HeroZoomMorphTransitionPlugin`, `SpatialDepthTransitionPlugin`, and backwards-compatible
///    5-arg custom plugins: right/left/down/up sibling offsets oppose each other cleanly,
///    exact zero-jump identity at `t = 0` and `t = 1`, and centered crossfade fallback for `.zero`.
/// 2. Real Apple Silicon Metal GPU offscreen pixel verification when jumping laterally between
///    sibling subgrids (`[0] -> [1] -> [3] -> [2] -> [0]`) via `CanvasInteractionController`.
final class Wave48DirectionalLateralTransitionTests: XCTestCase {

    private struct LegacyFiveArgPlugin: HierarchyTransitionPlugin {
        let id = "legacyFiveArg"
        let displayName = "Legacy Five Arg"
        let descriptionText = "Verifies default 6-arg extension forwarding."
        let defaultDuration: TimeInterval = 0.25

        func evaluate(
            progress: Double,
            direction: HierarchyTransitionDirection,
            sourceRect: CGRect,
            targetRect: CGRect,
            viewportSize: CGSize
        ) -> HierarchyTransitionFrame {
            HierarchyTransitionFrame(
                progress: progress,
                easedProgress: progress,
                outgoingScale: 1.0,
                outgoingOffset: SIMD2<Float>(12.0, -7.0),
                outgoingOpacity: Float(1.0 - progress),
                outgoingDim: 0.0,
                incomingScale: 1.0,
                incomingOffset: SIMD2<Float>(-12.0, 7.0),
                incomingOpacity: Float(progress),
                focusRingRect: targetRect,
                focusRingOpacity: 0.0
            )
        }
    }

    private func makeFourSiblingSubgridDocument() -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        let specs: [(title: String, bg: UInt32, childTitle: String, childBg: UInt32)] = [
            ("TopLeft", 0xffd6d6, "Alpha Red", 0xff6b6b),
            ("TopRight", 0xd6ffe0, "Bravo Green", 0x51cf66),
            ("BottomLeft", 0xd6e8ff, "Charlie Blue", 0x339af0),
            ("BottomRight", 0xfff3d6, "Delta Amber", 0xfcc419)
        ]
        for (idx, spec) in specs.enumerated() {
            sheet.root.grid?.cells[idx].text = spec.title
            sheet.root.grid?.cells[idx].background = spec.bg
            var c0 = Cell(text: "\(spec.childTitle) 1")
            c0.background = spec.childBg
            var c1 = Cell(text: "\(spec.childTitle) 2")
            c1.background = spec.bg
            var sub = try! Grid(cols: 2, rows: 1, cells: [c0, c1])
            sub.widths = [52, 52]
            sheet.root.grid?.cells[idx].grid = sub
        }
        sheet.view = [0]
        sheet.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        return SheetDocument(doc: sheet)
    }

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

    // MARK: - 1. Mathematical & Protocol Compatibility Verification

    func testDirectionalLateralRightLeftDownUpAndExactBoundaryIdentity() {
        // Confirm SpatialGatherTransitionPlugin stays #1 default plugin everywhere
        XCTAssertEqual(HierarchyTransitionRegistry.shared.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        let viewport = CGSize(width: 800, height: 600)
        let rect = CGRect(x: 60, y: 40, width: 680, height: 520)
        let plugins: [any HierarchyTransitionPlugin] = [
            SpatialGatherTransitionPlugin(),
            HeroZoomMorphTransitionPlugin(),
            SpatialDepthTransitionPlugin()
        ]

        let directions: [(label: String, vec: SIMD2<Float>, expectOutSignX: Float, expectOutSignY: Float)] = [
            ("right", SIMD2<Float>(1, 0), -1, 0),
            ("left", SIMD2<Float>(-1, 0), 1, 0),
            ("down", SIMD2<Float>(0, 1), 0, -1),
            ("up", SIMD2<Float>(0, -1), 0, 1)
        ]

        for plugin in plugins {
            for dir in directions {
                // Exact boundary identity at t = 0
                let f0 = plugin.evaluate(
                    progress: 0.0,
                    direction: .lateral,
                    sourceRect: rect,
                    targetRect: rect,
                    viewportSize: viewport,
                    lateralDirection: dir.vec
                )
                XCTAssertEqual(f0.outgoingScale, 1.0, accuracy: 1e-5, "\(plugin.id) \(dir.label) t=0 outgoingScale")
                XCTAssertEqual(f0.outgoingOffset.x, 0.0, accuracy: 1e-4, "\(plugin.id) \(dir.label) t=0 outgoingOffset.x")
                XCTAssertEqual(f0.outgoingOffset.y, 0.0, accuracy: 1e-4, "\(plugin.id) \(dir.label) t=0 outgoingOffset.y")
                XCTAssertEqual(f0.outgoingOpacity, 1.0, accuracy: 1e-5, "\(plugin.id) \(dir.label) t=0 outgoingOpacity")
                XCTAssertEqual(f0.incomingOpacity, 0.0, accuracy: 1e-5, "\(plugin.id) \(dir.label) t=0 incomingOpacity")
                XCTAssertEqual(f0.focusRingOpacity, 0.0, accuracy: 1e-5, "\(plugin.id) \(dir.label) t=0 focusRingOpacity")

                // Mid-flight directional opposition at t = 0.25 and t = 0.50
                for t in [0.25, 0.50] {
                    let f = plugin.evaluate(
                        progress: t,
                        direction: .lateral,
                        sourceRect: rect,
                        targetRect: rect,
                        viewportSize: viewport,
                        lateralDirection: dir.vec
                    )
                    XCTAssertGreaterThan(f.outgoingScale, 0.939)
                    XCTAssertLessThan(f.outgoingScale, 1.0)
                    XCTAssertGreaterThan(f.incomingScale, 0.939)
                    XCTAssertLessThan(f.incomingScale, 1.0)
                    XCTAssertGreaterThan(f.outgoingOpacity, 0.0)
                    XCTAssertLessThan(f.outgoingOpacity, 1.0)
                    XCTAssertGreaterThan(f.incomingOpacity, 0.0)
                    XCTAssertLessThan(f.incomingOpacity, 1.0)

                    if dir.expectOutSignX < 0 {
                        XCTAssertLessThan(f.outgoingOffset.x, 0.0, "\(plugin.id) right t=\(t): outgoing glides left")
                        XCTAssertGreaterThan(f.incomingOffset.x, 0.0, "\(plugin.id) right t=\(t): incoming glides in from right")
                    } else if dir.expectOutSignX > 0 {
                        XCTAssertGreaterThan(f.outgoingOffset.x, 0.0, "\(plugin.id) left t=\(t): outgoing glides right")
                        XCTAssertLessThan(f.incomingOffset.x, 0.0, "\(plugin.id) left t=\(t): incoming glides in from left")
                    }
                    if dir.expectOutSignY < 0 {
                        XCTAssertLessThan(f.outgoingOffset.y, 0.0, "\(plugin.id) down t=\(t): outgoing glides up")
                        XCTAssertGreaterThan(f.incomingOffset.y, 0.0, "\(plugin.id) down t=\(t): incoming glides in from bottom")
                    } else if dir.expectOutSignY > 0 {
                        XCTAssertGreaterThan(f.outgoingOffset.y, 0.0, "\(plugin.id) up t=\(t): outgoing glides down")
                        XCTAssertLessThan(f.incomingOffset.y, 0.0, "\(plugin.id) up t=\(t): incoming glides in from top")
                    }
                }

                // Exact boundary identity at t = 1
                let f1 = plugin.evaluate(
                    progress: 1.0,
                    direction: .lateral,
                    sourceRect: rect,
                    targetRect: rect,
                    viewportSize: viewport,
                    lateralDirection: dir.vec
                )
                XCTAssertEqual(f1.outgoingOpacity, 0.0, accuracy: 1e-5, "\(plugin.id) \(dir.label) t=1 outgoingOpacity")
                XCTAssertEqual(f1.incomingScale, 1.0, accuracy: 1e-5, "\(plugin.id) \(dir.label) t=1 incomingScale")
                XCTAssertEqual(f1.incomingOffset.x, 0.0, accuracy: 1e-4, "\(plugin.id) \(dir.label) t=1 incomingOffset.x")
                XCTAssertEqual(f1.incomingOffset.y, 0.0, accuracy: 1e-4, "\(plugin.id) \(dir.label) t=1 incomingOffset.y")
                XCTAssertEqual(f1.incomingOpacity, 1.0, accuracy: 1e-5, "\(plugin.id) \(dir.label) t=1 incomingOpacity")
                XCTAssertEqual(f1.focusRingOpacity, 0.0, accuracy: 1e-5, "\(plugin.id) \(dir.label) t=1 focusRingOpacity")
            }

            // `.zero` lateralDirection preserves centered crossfade fallback matching 5-arg evaluate
            let fallbackSixArg = plugin.evaluate(
                progress: 0.4,
                direction: .lateral,
                sourceRect: rect,
                targetRect: rect,
                viewportSize: viewport,
                lateralDirection: .zero
            )
            let legacyFiveArg = plugin.evaluate(
                progress: 0.4,
                direction: .lateral,
                sourceRect: rect,
                targetRect: rect,
                viewportSize: viewport
            )
            XCTAssertEqual(fallbackSixArg, legacyFiveArg, "\(plugin.id) zero lateralDirection must preserve centered crossfade fallback")
        }

        // Legacy 5-arg plugin inherits default 6-arg forwarding without breaking
        let legacy = LegacyFiveArgPlugin()
        let forwarded = legacy.evaluate(
            progress: 0.5,
            direction: .lateral,
            sourceRect: rect,
            targetRect: rect,
            viewportSize: viewport,
            lateralDirection: SIMD2<Float>(1, 0)
        )
        XCTAssertEqual(forwarded.outgoingOffset, SIMD2<Float>(12.0, -7.0))
        XCTAssertEqual(forwarded.incomingOffset, SIMD2<Float>(-12.0, 7.0))
    }

    // MARK: - 2. Real Apple Silicon Metal GPU Sibling Subgrid Lateral Jumps

    @MainActor
    func testMetalGPUDirectionalLateralSiblingJumpsOffscreenPixels() throws {
        let doc = makeFourSiblingSubgridDocument()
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

        // Render initial settled view [0] (TopLeft Red)
        let settledTopLeft = try canvasView.renderOffscreenImage()
        let settledTopLeftHash = pixelChecksum(settledTopLeft)

        let hops: [(toView: CellPath, expectedDir: SIMD2<Float>, label: String)] = [
            ([1], SIMD2<Float>(1, 0), "Right [0]->[1]"),
            ([3], SIMD2<Float>(0, 1), "Down [1]->[3]"),
            ([2], SIMD2<Float>(-1, 0), "Left [3]->[2]"),
            ([0], SIMD2<Float>(0, -1), "Up [2]->[0]")
        ]

        var prevSettledHash = settledTopLeftHash
        for hop in hops {
            // Switch doc.view laterally to sibling subgrid & sync controller
            doc.doc.view = hop.toView
            doc.choose(GridSelection(grid: hop.toView, x: 0, y: 0, w: 1, h: 1))
            controller.syncDocumentAndConfiguration(document: doc, configuration: cfg)

            let transStart = try XCTUnwrap(controller.activeHierarchyTransition, "\(hop.label): transition must start")
            XCTAssertEqual(transStart.direction, .lateral, "\(hop.label): must classify as .lateral")
            XCTAssertEqual(transStart.lateralDirection.x, hop.expectedDir.x, accuracy: 1e-4, "\(hop.label): dx")
            XCTAssertEqual(transStart.lateralDirection.y, hop.expectedDir.y, accuracy: 1e-4, "\(hop.label): dy")

            // Advance to 35% progress and verify directional offsets + GPU mid-transition pixels
            let midTime = transStart.startTime + transStart.duration * 0.35
            _ = controller.tickAnimation(at: midTime)
            let transMid = try XCTUnwrap(controller.activeHierarchyTransition, "\(hop.label): active at 35%")
            if hop.expectedDir.x > 0.5 {
                XCTAssertLessThan(transMid.currentFrame.outgoingOffset.x, 0.0)
                XCTAssertGreaterThan(transMid.currentFrame.incomingOffset.x, 0.0)
            } else if hop.expectedDir.x < -0.5 {
                XCTAssertGreaterThan(transMid.currentFrame.outgoingOffset.x, 0.0)
                XCTAssertLessThan(transMid.currentFrame.incomingOffset.x, 0.0)
            } else if hop.expectedDir.y > 0.5 {
                XCTAssertLessThan(transMid.currentFrame.outgoingOffset.y, 0.0)
                XCTAssertGreaterThan(transMid.currentFrame.incomingOffset.y, 0.0)
            } else if hop.expectedDir.y < -0.5 {
                XCTAssertGreaterThan(transMid.currentFrame.outgoingOffset.y, 0.0)
                XCTAssertLessThan(transMid.currentFrame.incomingOffset.y, 0.0)
            }

            let midImage = try canvasView.renderOffscreenImage()
            let midHash = pixelChecksum(midImage)

            // Finish transition & capture settled destination GPU pixels
            let endTime = transStart.startTime + transStart.duration + 0.05
            _ = controller.tickAnimation(at: endTime)
            XCTAssertNil(controller.activeHierarchyTransition, "\(hop.label): must settle cleanly")
            let settledImage = try canvasView.renderOffscreenImage()
            let settledHash = pixelChecksum(settledImage)

            XCTAssertNotEqual(settledHash, prevSettledHash, "\(hop.label): destination sibling pixels must differ from previous sibling")
            XCTAssertNotEqual(midHash, prevSettledHash, "\(hop.label): 35% GPU composite must differ from start sibling")
            XCTAssertNotEqual(midHash, settledHash, "\(hop.label): 35% GPU composite must differ from final settled sibling")
            prevSettledHash = settledHash
        }
    }
}
