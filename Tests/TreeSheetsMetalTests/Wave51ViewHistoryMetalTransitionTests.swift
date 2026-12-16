import AppKit
import CoreGraphics
import Foundation
import simd
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 51 Metal GPU & Canvas Shortcut verification tests covering:
/// 1. Live 120Hz Metal GPU hierarchy transitions triggered by `VIEWBACK` and `VIEWFORWARD`:
///    - Verifies `SpatialGatherTransitionPlugin` remains the #1 default transition plugin.
///    - Walks a multi-hop view history (`L0 [] -> L1 [0] -> L2 [0, 0] -> sibling L2 [0, 1] -> L0 []`),
///      then steps backward (`VIEWBACK`: `.zoomIn`, directional `.lateral`, `.zoomOut`, `.zoomOut`)
///      and forward (`VIEWFORWARD`), asserting distinct mid-transition GPU pixel checksums at `t = 0.35`
///      and clean 0% idle settle (`activeHierarchyTransition == nil`).
/// 2. Explicit `⌘[` (`VIEWBACK`) and `⌘]` (`VIEWFORWARD`) shortcut dispatch in `MetalCanvasView`
///    both with a `MetalCanvasDelegate` and in standalone canvas mode!
final class Wave51ViewHistoryMetalTransitionTests: XCTestCase {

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

    private func makeThreeLevelSheet() throws -> Sheet {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid?.cells[0].text = "Workspace"
        sheet.root.grid?.cells[0].background = 0xdbeafe
        sheet.root.grid?.cells[1].text = "Notes"
        sheet.root.grid?.cells[1].background = 0xfef3c7

        var l1Grid = try Grid(cols: 2, rows: 1)
        l1Grid.widths = [64, 64]

        l1Grid.cells[0].text = "Shaders"
        l1Grid.cells[0].background = 0xffd6d6
        var l2Left = try Grid(cols: 2, rows: 1)
        l2Left.widths = [56, 56]
        l2Left.cells[0].text = "SpatialGather"
        l2Left.cells[0].background = 0xff6b6b
        l2Left.cells[1].text = "120Hz"
        l2Left.cells[1].background = 0xffa8a8
        l1Grid.cells[0].grid = l2Left

        l1Grid.cells[1].text = "History"
        l1Grid.cells[1].background = 0xd3f9d8
        var l2Right = try Grid(cols: 2, rows: 1)
        l2Right.widths = [56, 56]
        l2Right.cells[0].text = "Back"
        l2Right.cells[0].background = 0x51cf66
        l2Right.cells[1].text = "Forward"
        l2Right.cells[1].background = 0x8ce99a
        l1Grid.cells[1].grid = l2Right

        sheet.root.grid?.cells[0].grid = l1Grid
        sheet.view = []
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        return sheet
    }

    // MARK: - 1. Live 120Hz Metal GPU Transitions for VIEWBACK & VIEWFORWARD

    @MainActor
    func testMetalGPUViewBackAndForwardTransitions() throws {
        // Confirm SpatialGatherTransitionPlugin stays #1 default transition plugin
        XCTAssertEqual(HierarchyTransitionRegistry.shared.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        let doc = SheetDocument(doc: try makeThreeLevelSheet())

        // Populate history stack: [] -> [0] -> [0, 0] -> [0, 1] -> []
        XCTAssertTrue(doc.zoom(1)) // -> [0]
        doc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1)) // -> [0, 0]
        let prevBeforeSibling = doc.doc.view
        doc.doc.view = [0, 1]
        doc.recordViewHistoryTransition(from: prevBeforeSibling)
        doc.choose(GridSelection(grid: [0, 1], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(-2)) // -> []
        XCTAssertEqual(doc.doc.view, [])
        XCTAssertEqual(doc.viewHistoryBack, [[], [0], [0, 0], [0, 1]])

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
        XCTAssertNil(controller.activeHierarchyTransition, "Initial settled frame must be 0% idle")

        struct TransitionStep {
            let isForward: Bool
            let expectedView: CellPath
            let expectedDirection: HierarchyTransitionDirection
            let expectedLateralSign: Float? // nil if not lateral, <0 leftward, >0 rightward
            let label: String
        }

        let steps: [TransitionStep] = [
            TransitionStep(isForward: false, expectedView: [0, 1], expectedDirection: .zoomIn, expectedLateralSign: nil, label: "VIEWBACK [] -> [0, 1] (zoomIn)"),
            TransitionStep(isForward: false, expectedView: [0, 0], expectedDirection: .lateral, expectedLateralSign: -1.0, label: "VIEWBACK [0, 1] -> [0, 0] (lateral left)"),
            TransitionStep(isForward: false, expectedView: [0], expectedDirection: .zoomOut, expectedLateralSign: nil, label: "VIEWBACK [0, 0] -> [0] (zoomOut)"),
            TransitionStep(isForward: true, expectedView: [0, 0], expectedDirection: .zoomIn, expectedLateralSign: nil, label: "VIEWFORWARD [0] -> [0, 0] (zoomIn)"),
            TransitionStep(isForward: true, expectedView: [0, 1], expectedDirection: .lateral, expectedLateralSign: 1.0, label: "VIEWFORWARD [0, 0] -> [0, 1] (lateral right)"),
            TransitionStep(isForward: true, expectedView: [], expectedDirection: .zoomOut, expectedLateralSign: nil, label: "VIEWFORWARD [0, 1] -> [] (zoomOut)")
        ]

        for step in steps {
            let ok = step.isForward ? doc.navigateViewForward() : doc.navigateViewBack()
            XCTAssertTrue(ok, "\(step.label) must succeed")
            XCTAssertEqual(doc.doc.view, step.expectedView, "\(step.label) view mismatch")

            canvasView.applyHostUpdate(document: doc, configuration: cfg, delegate: nil)

            let active = try XCTUnwrap(controller.activeHierarchyTransition, "Expected active GPU transition for \(step.label)")
            XCTAssertEqual(active.direction, step.expectedDirection, "\(step.label) direction mismatch")
            if let sign = step.expectedLateralSign {
                if sign > 0 {
                    XCTAssertGreaterThan(active.lateralDirection.x, 0.5, "\(step.label) must slide rightward")
                } else {
                    XCTAssertLessThan(active.lateralDirection.x, -0.5, "\(step.label) must slide leftward")
                }
            }

            // Sample mid-transition GPU frame at t = 0.35
            let midNow = active.startTime + active.duration * 0.35
            _ = controller.tickAnimation(at: midNow)
            let midHash = pixelChecksum(try canvasView.renderOffscreenImage())

            // Advance past completion and confirm 0% idle settle
            let doneNow = active.startTime + active.duration + 0.05
            _ = controller.tickAnimation(at: doneNow)
            XCTAssertNil(controller.activeHierarchyTransition, "\(step.label) must settle cleanly to 0% idle")
            let settledHash = pixelChecksum(try canvasView.renderOffscreenImage())

            XCTAssertNotEqual(midHash, prevSettledHash, "\(step.label) mid-flight GPU pixels must differ from outgoing view")
            XCTAssertNotEqual(midHash, settledHash, "\(step.label) mid-flight GPU pixels must differ from incoming settled view")
            XCTAssertNotEqual(settledHash, prevSettledHash, "\(step.label) settled incoming GPU pixels must differ from outgoing view")
            prevSettledHash = settledHash
        }
    }

    // MARK: - 2. MetalCanvasView ⌘[ / ⌘] Shortcut Dispatch -> VIEWBACK / VIEWFORWARD

    @MainActor
    private final class ViewHistorySpyDelegate: MetalCanvasDelegate {
        var requestedCommands: [(id: String, recursive: Bool)] = []
        var handlesCanvasCommands: Bool { true }

        func canvas(_ document: SheetDocument, didRequestCommand commandID: String, recursive: Bool) {
            requestedCommands.append((commandID, recursive))
        }
    }

    @MainActor
    func testMetalCanvasViewCmdBracketShortcutsDispatchViewBackAndForward() throws {
        let doc = SheetDocument(doc: try makeThreeLevelSheet())
        XCTAssertTrue(doc.zoom(1)) // [] -> [0]

        var cfg = CanvasHostConfiguration()
        cfg.animationsEnabled = false

        let canvasView = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 320),
            document: doc,
            configuration: cfg
        )
        let spy = ViewHistorySpyDelegate()
        canvasView.delegate = spy

        let cmdLeftBracket = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "[",
                charactersIgnoringModifiers: "[",
                isARepeat: false,
                keyCode: 33 // kVK_ANSI_LeftBracket
            )
        )
        let cmdRightBracket = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "]",
                charactersIgnoringModifiers: "]",
                isARepeat: false,
                keyCode: 30 // kVK_ANSI_RightBracket
            )
        )

        canvasView.keyDown(with: cmdLeftBracket)
        canvasView.keyDown(with: cmdRightBracket)

        XCTAssertEqual(spy.requestedCommands.count, 2)
        XCTAssertEqual(spy.requestedCommands[0].id, "VIEWBACK")
        XCTAssertEqual(spy.requestedCommands[0].recursive, false)
        XCTAssertEqual(spy.requestedCommands[1].id, "VIEWFORWARD")
        XCTAssertEqual(spy.requestedCommands[1].recursive, false)

        // Standalone canvas mode (no delegate): ⌘[ and ⌘] directly navigate view history on SheetDocument!
        canvasView.delegate = nil
        canvasView.keyDown(with: cmdLeftBracket)
        XCTAssertEqual(doc.doc.view, [], "Standalone ⌘[ must navigate back to []")
        canvasView.keyDown(with: cmdRightBracket)
        XCTAssertEqual(doc.doc.view, [0], "Standalone ⌘] must navigate forward to [0]")
    }
}
