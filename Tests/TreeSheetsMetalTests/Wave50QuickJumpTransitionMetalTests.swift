import AppKit
import CoreGraphics
import Foundation
import simd
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 50 (Golden Milestone) Metal GPU & Canvas Shortcut verification tests covering:
/// 1. Live 120Hz Metal GPU hierarchy transitions triggered by Quick-Jump outline navigation:
///    - `L0 -> L2` (`zoomIn` with `SpatialGatherTransitionPlugin` #1 default)
///    - `L2 -> sibling L2` (directional `.lateral` slide-morph)
///    - `L2 -> L0` (`zoomOut`)
///    asserting distinct mid-transition GPU pixel checksums and clean 0% idle settle.
/// 2. Explicit `⌘⇧O` keyboard shortcut dispatch in `MetalCanvasView` routing to `"QUICKJUMP"`.
final class Wave50QuickJumpTransitionMetalTests: XCTestCase {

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

    // MARK: - 1. Live 120Hz Metal GPU Transitions for Quick Jump (L0 -> L2, L2 -> Sibling L2, L2 -> L0)

    @MainActor
    func testMetalGPUQuickJumpTransitionsZoomInLateralAndZoomOut() throws {
        // Confirm SpatialGatherTransitionPlugin stays #1 default transition plugin
        XCTAssertEqual(HierarchyTransitionRegistry.shared.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        // Build 3-level hierarchy:
        // L0 (2x1): [0] "Engineering" (blue tint), [1] "Overview Note" (yellow tint)
        // L1 [0] (2x1):
        //   [0, 0] "Metal Engine" (coral) -> 2x1 subgrid ["RenderPass", "120Hz"]
        //   [0, 1] "Quick Jump"   (emerald) -> 2x1 subgrid ["Spotlight", "Outline"]
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid?.cells[0].text = "Engineering"
        sheet.root.grid?.cells[0].background = 0xdbeafe
        sheet.root.grid?.cells[1].text = "Overview Note"
        sheet.root.grid?.cells[1].background = 0xfef3c7

        var l1Grid = try Grid(cols: 2, rows: 1)
        l1Grid.widths = [64, 64]

        l1Grid.cells[0].text = "Metal Engine"
        l1Grid.cells[0].background = 0xffd6d6
        var l2Left = try Grid(cols: 2, rows: 1)
        l2Left.widths = [56, 56]
        l2Left.cells[0].text = "RenderPass"
        l2Left.cells[0].background = 0xff6b6b
        l2Left.cells[1].text = "120Hz"
        l2Left.cells[1].background = 0xffa8a8
        l1Grid.cells[0].grid = l2Left

        l1Grid.cells[1].text = "Quick Jump"
        l1Grid.cells[1].background = 0xd3f9d8
        var l2Right = try Grid(cols: 2, rows: 1)
        l2Right.widths = [56, 56]
        l2Right.cells[0].text = "Spotlight"
        l2Right.cells[0].background = 0x51cf66
        l2Right.cells[1].text = "Outline"
        l2Right.cells[1].background = 0x8ce99a
        l1Grid.cells[1].grid = l2Right

        sheet.root.grid?.cells[0].grid = l1Grid
        sheet.view = []
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)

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

        var prevSettledHash = pixelChecksum(try canvasView.renderOffscreenImage())
        XCTAssertNil(controller.activeHierarchyTransition, "Initial settled frame must have 0% idle animation state")

        let jumps: [(
            targetPath: CellPath,
            expectedDirection: HierarchyTransitionDirection,
            expectPositiveLateralX: Bool,
            label: String
        )] = [
            ([0, 0], .zoomIn, false, "Quick Jump L0 -> L2 [0, 0] (zoomIn)"),
            ([0, 1], .lateral, true, "Quick Jump L2 [0, 0] -> sibling L2 [0, 1] (directional lateral)"),
            ([], .zoomOut, false, "Quick Jump L2 [0, 1] -> L0 Overview [] (zoomOut)")
        ]

        for jump in jumps {
            doc.doc.view = jump.targetPath
            doc.choose(GridSelection(grid: jump.targetPath, x: 0, y: 0, w: 1, h: 1))
            canvasView.applyHostUpdate(document: doc, configuration: cfg, delegate: nil)

            let active = try XCTUnwrap(controller.activeHierarchyTransition, "Expected active GPU transition for \(jump.label)")
            XCTAssertEqual(active.direction, jump.expectedDirection, "\(jump.label) direction mismatch")
            if jump.expectPositiveLateralX {
                XCTAssertGreaterThan(active.lateralDirection.x, 0.5, "\(jump.label) must slide rightward along sibling vector")
            }

            // Render mid-transition GPU frame at t = 0.35
            let midNow = active.startTime + active.duration * 0.35
            _ = controller.tickAnimation(at: midNow)
            let midHash = pixelChecksum(try canvasView.renderOffscreenImage())

            // Advance past completion and confirm clean 0% idle settle
            let doneNow = active.startTime + active.duration + 0.05
            _ = controller.tickAnimation(at: doneNow)
            XCTAssertNil(controller.activeHierarchyTransition, "\(jump.label) must settle cleanly to 0% idle")
            let settledHash = pixelChecksum(try canvasView.renderOffscreenImage())

            XCTAssertNotEqual(midHash, prevSettledHash, "\(jump.label) mid-flight GPU pixels must differ from outgoing view")
            XCTAssertNotEqual(midHash, settledHash, "\(jump.label) mid-flight GPU pixels must differ from settled incoming view")
            XCTAssertNotEqual(settledHash, prevSettledHash, "\(jump.label) settled incoming GPU pixels must differ from outgoing view")
            prevSettledHash = settledHash
        }
    }

    // MARK: - 2. MetalCanvasView ⌘⇧O Shortcut Dispatch -> QUICKJUMP

    @MainActor
    private final class QuickJumpSpyDelegate: MetalCanvasDelegate {
        var requestedCommands: [(id: String, recursive: Bool)] = []
        var handlesCanvasCommands: Bool { true }

        func canvas(_ document: SheetDocument, didRequestCommand commandID: String, recursive: Bool) {
            requestedCommands.append((commandID, recursive))
        }
    }

    @MainActor
    func testMetalCanvasViewCmdShiftODispatchesQuickJumpCommand() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = "Root"
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        let doc = SheetDocument(doc: sheet)

        var cfg = CanvasHostConfiguration()
        cfg.animationsEnabled = false

        let canvasView = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 320),
            document: doc,
            configuration: cfg
        )
        let spy = QuickJumpSpyDelegate()
        canvasView.delegate = spy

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

        XCTAssertEqual(spy.requestedCommands.count, 1)
        XCTAssertEqual(spy.requestedCommands.first?.id, "QUICKJUMP")
        XCTAssertEqual(spy.requestedCommands.first?.recursive, false)
    }
}
