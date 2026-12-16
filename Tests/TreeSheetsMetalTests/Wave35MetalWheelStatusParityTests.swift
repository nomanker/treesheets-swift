import AppKit
import CoreGraphics
import Foundation
import XCTest
import TreeSheetsCore
import TreeSheetsMetal

/// Wave 35 Metal canvas regression suite verifying wheel/pinch exact C++ status messages,
/// vertical-thin `"nothing to resize"` guard, and hierarchical vs non-hierarchical (`⌘+⌥` / `⌘+⇧`) wheel parity
/// (`upstream/src/document.h:1376-1436`, `tscanvas.h:321-372`).
@MainActor
final class Wave35MetalWheelStatusParityTests: XCTestCase {

    func testWheelAndPinchStatusMessagesAndVerticalThinGuard() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        var sub = try Grid(cols: 1, rows: 1)
        sub.widths[0] = 60
        sub.cells[0].text = "Inner"
        sheet.root.grid!.widths[0] = 80
        sheet.root.grid!.cells[0].text = "Outer"
        sheet.root.grid!.cells[0].grid = sub
        let doc = SheetDocument(doc: sheet)
        doc.markWritten(doc.saveVersion, recovery: false)

        var cfg = CanvasHostConfiguration()
        cfg.hoverZoom = false
        let controller = CanvasInteractionController(
            document: doc,
            configuration: cfg,
            viewportSize: CGSize(width: 800, height: 600)
        )

        // 1. Vertical thin selection (`w == 0, h == 1`) with Option+wheel -> `"nothing to resize"`, zero dirty, zero undo
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 0, h: 1))
        let thinOutcome = controller.handleScrollWheel(
            deltaX: 0,
            deltaY: 120,
            hasPreciseDeltas: true,
            modifiers: [.option],
            at: CGPoint(x: 100, y: 100),
            deltaMode: 0,
            animated: false
        )
        XCTAssertEqual(thinOutcome, .none)
        XCTAssertEqual(controller.lastWheelStatusMessage, "nothing to resize")
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.doc.root.grid?.widths[0], 80)

        // 2. Option+wheel (hierarchical) vs Cmd+Option+wheel (non-hierarchical)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        let incW = controller.handleScrollWheel(
            deltaX: 0,
            deltaY: 120,
            hasPreciseDeltas: true,
            modifiers: [.option],
            at: CGPoint(x: 100, y: 100),
            deltaMode: 0,
            animated: false
        )
        XCTAssertEqual(incW, .resizedWidth)
        XCTAssertEqual(controller.lastWheelStatusMessage, "Column width increased.")
        XCTAssertEqual(doc.doc.root.grid?.widths[0], 85)
        XCTAssertEqual(doc.doc.cell(at: [0])?.grid?.widths[0], 65)

        let decWNH = controller.handleScrollWheel(
            deltaX: 0,
            deltaY: -120,
            hasPreciseDeltas: true,
            modifiers: [.command, .option],
            at: CGPoint(x: 100, y: 100),
            deltaMode: 0,
            animated: false
        )
        XCTAssertEqual(decWNH, .resizedWidth)
        XCTAssertEqual(controller.lastWheelStatusMessage, "Column width decreased.")
        XCTAssertEqual(doc.doc.root.grid?.widths[0], 80)
        XCTAssertEqual(doc.doc.cell(at: [0])?.grid?.widths[0], 65, "Cmd+Option+wheel must be non-hierarchical")

        // 3. Shift+wheel (hierarchical) vs Cmd+Shift+wheel (non-hierarchical)
        let incSize = controller.handleScrollWheel(
            deltaX: 0,
            deltaY: 120,
            hasPreciseDeltas: true,
            modifiers: [.shift],
            at: CGPoint(x: 100, y: 100),
            deltaMode: 0,
            animated: false
        )
        XCTAssertEqual(incSize, .resizedText)
        XCTAssertEqual(controller.lastWheelStatusMessage, "Text size increased.")
        XCTAssertEqual(doc.doc.cell(at: [0])?.size, -1)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.size, -1)

        let decSizeNH = controller.handleScrollWheel(
            deltaX: 0,
            deltaY: -120,
            hasPreciseDeltas: true,
            modifiers: [.command, .shift],
            at: CGPoint(x: 100, y: 100),
            deltaMode: 0,
            animated: false
        )
        XCTAssertEqual(decSizeNH, .resizedText)
        XCTAssertEqual(controller.lastWheelStatusMessage, "Text size decreased.")
        XCTAssertEqual(doc.doc.cell(at: [0])?.size, 0)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.size, -1, "Cmd+Shift+wheel must be non-hierarchical")

        // 4. Cmd+wheel zoom & pinch zoom status messages (`document.h:1431`, `tscanvas.h:369-370`)
        let zoomInWheel = controller.handleScrollWheel(
            deltaX: 0,
            deltaY: 120,
            hasPreciseDeltas: true,
            modifiers: [.command],
            at: CGPoint(x: 100, y: 100),
            deltaMode: 0,
            animated: false
        )
        XCTAssertEqual(zoomInWheel, .zoomed)
        XCTAssertEqual(controller.lastWheelStatusMessage, "Zoomed in.")
        XCTAssertEqual(doc.doc.view, [0])

        let zoomOutWheel = controller.handleScrollWheel(
            deltaX: 0,
            deltaY: -120,
            hasPreciseDeltas: true,
            modifiers: [.command],
            at: CGPoint(x: 100, y: 100),
            deltaMode: 0,
            animated: false
        )
        XCTAssertEqual(zoomOutWheel, .zoomed)
        XCTAssertEqual(controller.lastWheelStatusMessage, "Zoomed out.")
        XCTAssertEqual(doc.doc.view, [])

        // Trackpad pinch zoom in / out
        let pinchedIn = controller.handleMagnify(
            magnification: 0.5,
            at: CGPoint(x: 100, y: 100),
            phase: .began,
            animated: false
        )
        XCTAssertTrue(pinchedIn)
        XCTAssertEqual(controller.lastWheelStatusMessage, "Zoomed in.")
        XCTAssertEqual(doc.doc.view, [0])

        let pinchedOut = controller.handleMagnify(
            magnification: -0.35,
            at: CGPoint(x: 100, y: 100),
            phase: .began,
            animated: false
        )
        XCTAssertTrue(pinchedOut)
        XCTAssertEqual(controller.lastWheelStatusMessage, "Zoomed out.")
        XCTAssertEqual(doc.doc.view, [])
    }
}
