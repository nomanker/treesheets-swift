import AppKit
import CoreGraphics
import Metal
import QuartzCore
import SwiftUI
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

private typealias Picture = TreeSheetsCore.Picture

@MainActor
final class CanvasInteractionTests: XCTestCase {

    private static let examplesDirectory = "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet/upstream/TS/examples"

    // MARK: - Offscreen Window & Synthetic Event Harness

    private struct CanvasHarness {
        let window: NSWindow
        let view: MetalCanvasView
        let delegate: ClosureMetalCanvasDelegate
    }

    private func ensureAppInitialized() {
        _ = NSApplication.shared
    }

    private func loadPersonelFileDocument() throws -> SheetDocument {
        let url = URL(fileURLWithPath: Self.examplesDirectory).appendingPathComponent("personel_file.cts")
        let bytes = try Data(contentsOf: url)
        let sheet = try TreeSheetsCTS.readCTS(bytes)
        return SheetDocument(doc: sheet, name: "personel_file.cts", fileURL: url)
    }

    private func mountOffscreenCanvas(
        document: SheetDocument,
        configuration: CanvasHostConfiguration = CanvasHostConfiguration(),
        size: NSSize = NSSize(width: 1000, height: 700),
        delegate explicitDelegate: ClosureMetalCanvasDelegate? = nil
    ) -> CanvasHarness {
        ensureAppInitialized()
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false

        let delegate = explicitDelegate ?? ClosureMetalCanvasDelegate()
        let canvasView = MetalCanvasView(
            frame: NSRect(origin: .zero, size: size),
            document: document,
            configuration: configuration,
            delegate: delegate
        )
        canvasView.autoresizingMask = [.width, .height]
        window.contentView = canvasView
        window.layoutIfNeeded()
        _ = window.makeFirstResponder(canvasView)
        canvasView.controller.stopCameraAnimationImmediately()
        canvasView.renderNow()
        return CanvasHarness(window: window, view: canvasView, delegate: delegate)
    }

    private func sendMouseClick(
        to view: MetalCanvasView,
        atDocumentPoint docPoint: CGPoint,
        modifiers: NSEvent.ModifierFlags = [],
        clickCount: Int = 1
    ) {
        let winPt = view.windowPoint(forDocumentPoint: docPoint)
        let now = ProcessInfo.processInfo.systemUptime
        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: winPt,
            modifierFlags: modifiers,
            timestamp: now,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 1,
            clickCount: clickCount,
            pressure: 1.0
        ) {
            view.mouseDown(with: down)
        }
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: winPt,
            modifierFlags: modifiers,
            timestamp: now + 0.01,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 1,
            clickCount: clickCount,
            pressure: 0.0
        ) {
            view.mouseUp(with: up)
        }
    }

    private func sendMouseDrag(
        to view: MetalCanvasView,
        fromDocumentPoint startDoc: CGPoint,
        toDocumentPoint endDoc: CGPoint,
        steps: Int = 6,
        modifiers: NSEvent.ModifierFlags = [],
        release: Bool = true
    ) {
        let startWin = view.windowPoint(forDocumentPoint: startDoc)
        let endWin = view.windowPoint(forDocumentPoint: endDoc)
        let winNum = view.window?.windowNumber ?? 0
        var ts = ProcessInfo.processInfo.systemUptime

        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: startWin,
            modifierFlags: modifiers,
            timestamp: ts,
            windowNumber: winNum,
            context: nil,
            eventNumber: 10,
            clickCount: 1,
            pressure: 1.0
        ) {
            view.mouseDown(with: down)
        }

        let totalSteps = max(1, steps)
        for i in 1...totalSteps {
            ts += 0.008
            let frac = CGFloat(i) / CGFloat(totalSteps)
            let pt = NSPoint(
                x: startWin.x + (endWin.x - startWin.x) * frac,
                y: startWin.y + (endWin.y - startWin.y) * frac
            )
            if let drag = NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: pt,
                modifierFlags: modifiers,
                timestamp: ts,
                windowNumber: winNum,
                context: nil,
                eventNumber: 10 + i,
                clickCount: 1,
                pressure: 1.0
            ) {
                view.mouseDragged(with: drag)
            }
        }

        if release {
            ts += 0.008
            if let up = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: endWin,
                modifierFlags: modifiers,
                timestamp: ts,
                windowNumber: winNum,
                context: nil,
                eventNumber: 100,
                clickCount: 1,
                pressure: 0.0
            ) {
                view.mouseUp(with: up)
            }
        }
    }

    private func sendKeyDown(
        to view: MetalCanvasView,
        characters: String,
        charactersIgnoringModifiers: String? = nil,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = []
    ) {
        if let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers ?? characters,
            isARepeat: false,
            keyCode: keyCode
        ) {
            view.keyDown(with: event)
        }
    }

    // MARK: - 1. personel_file.cts Selection, Multi-Selection, Thin Selection & Column Divider Drag + Undo (R036)

    func testPersonelFileSelectionMultiSelectionThinLineAndColumnDividerDragUndo() throws {
        let doc = try loadPersonelFileDocument()
        // Zoom into [0] where personel_file.cts has its multi-column personnel table
        doc.choose(doc.doc.selectionFor(path: [0]))
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [0])

        var activatedCount = 0
        var mutatedCount = 0
        let delegate = ClosureMetalCanvasDelegate(
            onActivate: { _ in activatedCount += 1 },
            onMutate: { _ in mutatedCount += 1 }
        )

        var config = CanvasHostConfiguration()
        config.viewOptions.thin = true
        let harness = mountOffscreenCanvas(document: doc, configuration: config, delegate: delegate)
        let view = harness.view
        defer { harness.window.close() }

        let rootLayout = view.controller.currentLayout()
        let grid = try XCTUnwrap(doc.doc.cell(at: [0])?.grid)
        XCTAssertGreaterThanOrEqual(grid.cols, 3)
        XCTAssertGreaterThanOrEqual(grid.rows, 3)

        // 1. Single-click selection on cell (col 0, row 0) -> path [0, 0]
        let cell00Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 0], in: rootLayout))
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: cell00Box.frame.midX, y: cell00Box.frame.midY))
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.extraSelections.isEmpty)
        XCTAssertGreaterThanOrEqual(activatedCount, 1)
        XCTAssertGreaterThanOrEqual(mutatedCount, 1)

        // 2. Cmd + click scattered multi-selection on non-adjacent cell (col 2, row 2)
        let cell22Path = [0, 2 * grid.cols + 2]
        let cell22Box = try XCTUnwrap(TreeSheetsLayout.box(for: cell22Path, in: rootLayout))
        sendMouseClick(
            to: view,
            atDocumentPoint: CGPoint(x: cell22Box.frame.midX, y: cell22Box.frame.midY),
            modifiers: [.command]
        )
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [0], x: 2, y: 2, w: 1, h: 1))
        XCTAssertEqual(doc.extraSelections, [GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)])

        // Cmd + click again on (col 0, row 0) toggles it out of extraSelections
        sendMouseClick(
            to: view,
            atDocumentPoint: CGPoint(x: cell00Box.frame.midX, y: cell00Box.frame.midY),
            modifiers: [.command]
        )
        XCTAssertTrue(doc.extraSelections.isEmpty)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [0], x: 2, y: 2, w: 1, h: 1))

        // 3. Shift + click rectangular range selection from (0, 0) to (2, 1) -> 3x2 selection
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: cell00Box.frame.midX, y: cell00Box.frame.midY))
        let cell21Path = [0, 1 * grid.cols + 2]
        let cell21Box = try XCTUnwrap(TreeSheetsLayout.box(for: cell21Path, in: rootLayout))
        sendMouseClick(
            to: view,
            atDocumentPoint: CGPoint(x: cell21Box.frame.midX, y: cell21Box.frame.midY),
            modifiers: [.shift]
        )
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [0], x: 0, y: 0, w: 3, h: 2))

        // 4. Thin grid-line selection between row 0 and row 1 (`h == 0`)
        let rowBorderPoint = CGPoint(x: cell00Box.frame.midX, y: cell00Box.frame.maxY - 0.5)
        sendMouseClick(to: view, atDocumentPoint: rowBorderPoint)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [0], x: 0, y: 1, w: 1, h: 0))

        // Also test thin vertical grid-line click without dragging (`w == 0`)
        let colBorderClickPoint = CGPoint(x: cell00Box.frame.maxX - 0.5, y: cell00Box.frame.midY)
        sendMouseClick(to: view, atDocumentPoint: colBorderClickPoint)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [0], x: 1, y: 0, w: 0, h: 1))

        // 5. Column divider live drag across multiple frames + single-step Undo (R036)
        let originalCol0Width = try XCTUnwrap(doc.doc.cell(at: [0])?.grid?.widths[0])
        let cell10Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 1], in: rootLayout))
        let dividerX = (cell00Box.frame.maxX + cell10Box.frame.minX) * 0.5
        let dividerStart = CGPoint(x: dividerX, y: cell00Box.frame.midY)
        let dividerEnd = CGPoint(x: dividerX + 72.0, y: cell00Box.frame.midY)

        XCTAssertFalse(doc.dirty)
        sendMouseDrag(
            to: view,
            fromDocumentPoint: dividerStart,
            toDocumentPoint: dividerEnd,
            steps: 8
        )

        let widenedCol0Width = try XCTUnwrap(doc.doc.cell(at: [0])?.grid?.widths[0])
        XCTAssertGreaterThan(widenedCol0Width, originalCol0Width)
        XCTAssertTrue(doc.dirty)

        // R036: All 8 drag steps must be coalesced into ONE single undo entry!
        doc.undo()
        let restoredCol0Width = try XCTUnwrap(doc.doc.cell(at: [0])?.grid?.widths[0])
        XCTAssertEqual(restoredCol0Width, originalCol0Width)
        XCTAssertFalse(doc.dirty)
    }

    // MARK: - 2. NSTextInputClient Native Chinese Pinyin IME Flow & Escape Preservation (R001)

    func testNSTextInputClientChinesePinyinIMEFlowAndEscapePreservationR001() throws {
        let doc = try loadPersonelFileDocument()
        let harryPath: CellPath = [0, 14]
        XCTAssertEqual(doc.doc.cell(at: harryPath)?.text, "Harry")

        // Zoom to [0] and mount in offscreen NSWindow
        doc.choose(doc.doc.selectionFor(path: [0]))
        _ = doc.zoom(1)
        let harness = mountOffscreenCanvas(document: doc)
        let view = harness.view
        defer { harness.window.close() }

        // Select cell 0.14 ("Harry") and enter inline editing
        let layoutBefore = view.controller.currentLayout()
        let harryBox = try XCTUnwrap(TreeSheetsLayout.box(for: harryPath, in: layoutBefore))
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: harryBox.frame.midX, y: harryBox.frame.midY))
        XCTAssertEqual(doc.onePath, harryPath)

        doc.begin(.all)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.changed, false)
        let revisionBeforeIME = doc.revision
        XCTAssertFalse(doc.canUndo)

        // Simulate macOS Chinese Pinyin IME intermediate & candidate marked text
        let composed = "Harry 核验"
        let composedUTF16Len = (composed as NSString).length
        view.setMarkedText(
            composed,
            selectedRange: NSRange(location: composedUTF16Len, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.markedRange(), NSRange(location: 0, length: composedUTF16Len))
        XCTAssertEqual(view.selectedRange(), NSRange(location: composedUTF16Len, length: 0))

        // Intermediate IME composition MUST NOT push undo history snapshots or mutate committed cell text yet!
        XCTAssertEqual(doc.revision, revisionBeforeIME)
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.doc.cell(at: harryPath)?.text, "Harry")

        // Verify attributedSubstring reflects live composed string
        var actualAttrRange = NSRange(location: 0, length: 0)
        let subAttr = view.attributedSubstring(
            forProposedRange: NSRange(location: 6, length: 2),
            actualRange: &actualAttrRange
        )
        XCTAssertEqual(subAttr?.string, "核验")
        XCTAssertEqual(actualAttrRange, NSRange(location: 6, length: 2))

        // Verify firstRect(forCharacterRange:actualRange:) returns non-zero screen rect for candidate bar placement
        var actualCandidateRange = NSRange(location: 0, length: 0)
        let candidateScreenRect = view.firstRect(
            forCharacterRange: NSRange(location: 6, length: 2),
            actualRange: &actualCandidateRange
        )
        XCTAssertGreaterThan(candidateScreenRect.width, 0.0)
        XCTAssertGreaterThan(candidateScreenRect.height, 0.0)
        XCTAssertEqual(actualCandidateRange, NSRange(location: 6, length: 2))

        // Verify live Metal frame renders IME composition underline without crashing
        let sceneWithIME = view.controller.buildRenderScene(caretVisible: true)
        XCTAssertEqual(sceneWithIME.inlineEdit?.markedScalarRange, 0..<composed.unicodeScalars.count)
        view.renderNow()
        let offscreenIMEImage = try view.renderOffscreenImage()
        XCTAssertGreaterThan(offscreenIMEImage.width, 0)
        XCTAssertGreaterThan(offscreenIMEImage.height, 0)

        // Commit IME composition via insertText
        view.insertText(composed, replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.markedRange().location, NSNotFound)
        XCTAssertEqual(doc.doc.cell(at: harryPath)?.text, "Harry 核验")
        XCTAssertTrue(doc.canUndo)

        // Finish editing (Return -> `ENTERCELL` commits and advances down onto thin line), then re-select `harryPath`,
        // re-enter editing (Return), and press Escape WITHOUT edits -> R001 must preserve "Harry 核验"!
        sendKeyDown(to: view, characters: "\r", keyCode: 36)
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: harryPath)?.text, "Harry 核验")
        XCTAssertEqual(doc.doc.selection?.h, 0, "Return while inline editing must advance down onto the thin line (`ENTERCELL` parity)")

        doc.choose(doc.doc.selectionFor(path: harryPath))
        sendKeyDown(to: view, characters: "\r", keyCode: 36)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.changed, false)

        // Send Escape (keyCode 53) without any edits in this second session
        sendKeyDown(to: view, characters: "\u{1b}", keyCode: 53)
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: harryPath)?.text, "Harry 核验", "R001: Escape without edits must preserve committed text")
    }

    // MARK: - 3. Stationary 8-Point Photo Resize & Independent Detail/Overview Scales (R084)

    func testStationaryEightPointPhotoResizePreservesOverviewThumbnailAndSupportsUndoR084() throws {
        let doc = try loadPersonelFileDocument()
        let photoCellPath: CellPath = [0, 2]
        let initialCell = try XCTUnwrap(doc.doc.cell(at: photoCellPath))
        XCTAssertGreaterThanOrEqual(initialCell.image, 0)

        let harness = mountOffscreenCanvas(document: doc)
        let view = harness.view
        defer { harness.window.close() }

        // 1. Record overview photo width at `view = []`
        XCTAssertEqual(doc.doc.view, [])
        let overviewLayoutBefore = view.controller.currentLayout()
        let overviewPhotoBoxBefore = try XCTUnwrap(TreeSheetsLayout.box(for: photoCellPath, in: overviewLayoutBefore))
        let overviewPicRectBefore = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: overviewPhotoBoxBefore))
        let overviewWidthBefore = overviewPicRectBefore.width
        XCTAssertGreaterThan(overviewWidthBefore, 1.0)

        // 2. Zoom into `view = [0]` and select cell `0.2`
        doc.choose(doc.doc.selectionFor(path: [0]))
        XCTAssertTrue(doc.zoom(1))
        doc.choose(doc.doc.selectionFor(path: photoCellPath))
        view.applyHostUpdate(document: doc, configuration: view.configuration, delegate: harness.delegate)
        view.controller.stopCameraAnimationImmediately()

        let detailLayoutBefore = view.controller.currentLayout()
        let detailPhotoBoxBefore = try XCTUnwrap(TreeSheetsLayout.box(for: photoCellPath, in: detailLayoutBefore))
        let detailPicRectBefore = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: detailPhotoBoxBefore))
        let detailWidthBefore = detailPicRectBefore.width
        XCTAssertGreaterThan(detailWidthBefore, 1.0)

        // 3. Begin dragging `.right` handle `+24pt` and verify layout stays stationary mid-drag
        let rightHandleDocPt = PictureResizeHandle.right.position(in: detailPicRectBefore)
        let draggedHandleDocPt = CGPoint(x: rightHandleDocPt.x + 24.0, y: rightHandleDocPt.y)
        let layoutCountBeforeDrag = view.controller.layoutComputationCount

        sendMouseDrag(
            to: view,
            fromDocumentPoint: rightHandleDocPt,
            toDocumentPoint: draggedHandleDocPt,
            steps: 5,
            release: false
        )

        // Mid-drag: preview rect is live (+24pt wider, left edge pinned!), layout was NOT recomputed, document NOT mutated yet!
        XCTAssertTrue(view.controller.isResizingPhoto)
        let preview = try XCTUnwrap(view.controller.picturePreview)
        XCTAssertEqual(preview.cellPath, photoCellPath)
        XCTAssertEqual(preview.previewRect.minX, detailPicRectBefore.minX, accuracy: 0.5)
        XCTAssertEqual(preview.previewRect.width, detailWidthBefore + 24.0, accuracy: 1.0)
        XCTAssertEqual(view.controller.layoutComputationCount, layoutCountBeforeDrag, "Sheet layout must remain stationary during photo drag")
        XCTAssertFalse(doc.dirty)

        // Render live preview frame via Metal without crashing
        _ = try view.renderOffscreenImage()

        // Release mouse to commit resize in a single undoable step
        let endWinPt = view.windowPoint(forDocumentPoint: draggedHandleDocPt)
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: endWinPt,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.1,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 99,
            clickCount: 1,
            pressure: 0.0
        ) {
            view.mouseUp(with: up)
        }

        XCTAssertFalse(view.controller.isResizingPhoto)
        XCTAssertNil(view.controller.picturePreview)
        XCTAssertTrue(doc.dirty)

        let detailLayoutAfter = view.controller.currentLayout()
        let detailPhotoBoxAfter = try XCTUnwrap(TreeSheetsLayout.box(for: photoCellPath, in: detailLayoutAfter))
        let detailPicRectAfter = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: detailPhotoBoxAfter))
        XCTAssertGreaterThan(detailPicRectAfter.width, detailWidthBefore + 20.0)

        // 4. Zoom back out to `view = []`: overview thumbnail width MUST remain unchanged (R084)!
        XCTAssertTrue(doc.zoom(-1))
        XCTAssertEqual(doc.doc.view, [])
        view.applyHostUpdate(document: doc, configuration: view.configuration, delegate: harness.delegate)
        view.controller.stopCameraAnimationImmediately()

        let overviewLayoutAfter = view.controller.currentLayout()
        let overviewPhotoBoxAfter = try XCTUnwrap(TreeSheetsLayout.box(for: photoCellPath, in: overviewLayoutAfter))
        let overviewPicRectAfter = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: overviewPhotoBoxAfter))
        XCTAssertEqual(overviewPicRectAfter.width, overviewWidthBefore, accuracy: 0.01, "R084: Detail view resize must not alter outer overview thumbnail width")

        // 5. Undo restores original detail photo width in one step
        doc.choose(doc.doc.selectionFor(path: [0]))
        XCTAssertTrue(doc.zoom(1))
        doc.undo()
        XCTAssertFalse(doc.dirty)

        let detailLayoutRestored = view.controller.currentLayout()
        let detailBoxRestored = try XCTUnwrap(TreeSheetsLayout.box(for: photoCellPath, in: detailLayoutRestored))
        let detailRectRestored = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: detailBoxRestored))
        XCTAssertEqual(detailRectRestored.width, detailWidthBefore, accuracy: 0.01)
    }

    // MARK: - 4. Escape Mid-Photo-Drag Cancels Cleanly Without Modifying Revision or Dirty

    func testEscapeMidPhotoDragCancelsWithZeroMutation() throws {
        let doc = try loadPersonelFileDocument()
        let photoCellPath: CellPath = [0, 2]
        doc.choose(doc.doc.selectionFor(path: [0]))
        XCTAssertTrue(doc.zoom(1))
        doc.choose(doc.doc.selectionFor(path: photoCellPath))

        let harness = mountOffscreenCanvas(document: doc)
        let view = harness.view
        defer { harness.window.close() }

        let initialRevision = doc.revision
        XCTAssertFalse(doc.dirty)
        let initialImageIndex = try XCTUnwrap(doc.doc.cell(at: photoCellPath)?.image)

        let layoutBefore = view.controller.currentLayout()
        let box = try XCTUnwrap(TreeSheetsLayout.box(for: photoCellPath, in: layoutBefore))
        let picRect = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: box))
        let brHandle = PictureResizeHandle.bottomRight.position(in: picRect)

        // Drag bottom-right handle +36pt without releasing
        sendMouseDrag(
            to: view,
            fromDocumentPoint: brHandle,
            toDocumentPoint: CGPoint(x: brHandle.x + 36.0, y: brHandle.y + 36.0),
            steps: 4,
            release: false
        )
        XCTAssertTrue(view.controller.isResizingPhoto)
        XCTAssertNotNil(view.controller.picturePreview)

        // Press Escape mid-drag!
        sendKeyDown(to: view, characters: "\u{1b}", keyCode: 53)

        XCTAssertFalse(view.controller.isResizingPhoto)
        XCTAssertNil(view.controller.picturePreview)
        XCTAssertEqual(doc.revision, initialRevision)
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.doc.cell(at: photoCellPath)?.image, initialImageIndex)

        // Subsequent mouseUp after Escape must be a no-op
        let releaseWinPt = view.windowPoint(forDocumentPoint: CGPoint(x: brHandle.x + 36.0, y: brHandle.y + 36.0))
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: releaseWinPt,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.1,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 101,
            clickCount: 1,
            pressure: 0.0
        ) {
            view.mouseUp(with: up)
        }
        XCTAssertEqual(doc.revision, initialRevision)
        XCTAssertFalse(doc.dirty)
    }

    // MARK: - 5. Pointer-Anchored Zoom, Smooth 130ms Transition Completion & Display-Link Idle Stop

    func testPointerAnchoredZoomSmoothTransitionAndDisplayLinkIdleStop() throws {
        let doc = try loadPersonelFileDocument()
        var config = CanvasHostConfiguration()
        config.hoverZoom = true
        let harness = mountOffscreenCanvas(document: doc, configuration: config)
        let view = harness.view
        defer { harness.window.close() }

        // At idle (not editing, not animating, not edge-scrolling), display link MUST be stopped (0% idle GPU)
        XCTAssertFalse(view.isDisplayLinkActive)
        XCTAssertFalse(view.controller.isAnimatingCamera)

        let rootLayout = view.controller.currentLayout()
        let cell0Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: rootLayout))

        // Pick a cursor point inside cell [0] and record the exact deepest cell under the cursor & its local (fx, fy)
        let anchorDocBefore = CGPoint(
            x: cell0Box.x + 0.35 * cell0Box.w,
            y: cell0Box.y + 0.40 * cell0Box.h
        )
        let hoveredCellBefore = try XCTUnwrap(TreeSheetsLayout.hitTestCell(in: rootLayout, at: anchorDocBefore))
        let hoveredPath = hoveredCellBefore.path
        let hoveredFx = (Double(anchorDocBefore.x) - hoveredCellBefore.x) / hoveredCellBefore.w
        let hoveredFy = (Double(anchorDocBefore.y) - hoveredCellBefore.y) / hoveredCellBefore.h
        let cursorViewPoint = view.controller.presentedCamera.documentToScreen(anchorDocBefore)

        // Trigger pointer-anchored pinch zoom-in exceeding log(1.4) threshold (`magnification = +0.45`)
        let zoomed = view.controller.handleMagnify(
            magnification: 0.45,
            at: cursorViewPoint,
            phase: .changed,
            animated: true
        )
        view.requestRender()

        XCTAssertTrue(zoomed)
        XCTAssertEqual(doc.doc.view, [0])

        // Immediately after zoom: 120Hz Metal GPU Hero Zoom Morph transition is active AND ProMotion display link is running!
        XCTAssertTrue(view.controller.isAnimatingHierarchyTransition)
        XCTAssertTrue(view.isDisplayLinkActive)
        let inTrans = try XCTUnwrap(view.controller.activeHierarchyTransition)
        XCTAssertLessThan(inTrans.currentFrame.incomingScale, 1.0)

        // Step intermediate frames across the ease-out GPU transition
        let startTs = inTrans.startTime
        let inDur = inTrans.duration
        view.stepDisplayLink(at: startTs + inDur * 0.45)
        XCTAssertTrue(view.controller.isAnimatingHierarchyTransition)
        XCTAssertTrue(view.isDisplayLinkActive)

        // Step past completion -> transition settles onto exact targetCamera AND display link stops (0% idle GPU)!
        view.stepDisplayLink(at: startTs + inDur + 0.05)
        XCTAssertFalse(view.controller.isAnimatingHierarchyTransition)
        XCTAssertFalse(view.controller.isAnimatingCamera)
        XCTAssertFalse(view.isDisplayLinkActive, "DisplayLink must automatically pause/invalidate at idle (0% idle GPU)")
        XCTAssertEqual(view.controller.presentedCamera, view.controller.targetCamera)

        // Verify pointer-anchored accuracy: relative (fx, fy) of the hovered cell stays locked under cursorViewPoint!
        let zoomedLayout = view.controller.currentLayout()
        XCTAssertEqual(zoomedLayout.path, [0])
        let hoveredCellAfterZoom = try XCTUnwrap(TreeSheetsLayout.box(for: hoveredPath, in: zoomedLayout))
        let expectedAnchoredDoc = CGPoint(
            x: hoveredCellAfterZoom.x + hoveredFx * hoveredCellAfterZoom.w,
            y: hoveredCellAfterZoom.y + hoveredFy * hoveredCellAfterZoom.h
        )
        let actualScreenAfterZoom = view.controller.presentedCamera.documentToScreen(expectedAnchoredDoc)
        XCTAssertEqual(actualScreenAfterZoom.x, cursorViewPoint.x, accuracy: 0.25)
        XCTAssertEqual(actualScreenAfterZoom.y, cursorViewPoint.y, accuracy: 0.25)

        // Now pinch zoom-out (`magnification = -0.35`, log(0.65) < -log(1.4)) anchored at cursorViewPoint
        let zoomedOut = view.controller.handleMagnify(
            magnification: -0.35,
            at: cursorViewPoint,
            phase: .ended,
            animated: true
        )
        view.requestRender()
        XCTAssertTrue(zoomedOut)
        XCTAssertEqual(doc.doc.view, [])
        XCTAssertTrue(view.controller.isAnimatingHierarchyTransition)
        XCTAssertTrue(view.isDisplayLinkActive)

        let outTrans = try XCTUnwrap(view.controller.activeHierarchyTransition)
        // Step past both zoom-out morph and post-landing cell highlight pulse -> 0% idle!
        view.stepDisplayLink(at: outTrans.startTime + outTrans.duration + 0.80)
        XCTAssertFalse(view.controller.isAnimatingHierarchyTransition)
        XCTAssertFalse(view.controller.isAnimatingLandingPulse)
        XCTAssertFalse(view.controller.isAnimatingCamera)
        XCTAssertFalse(view.isDisplayLinkActive)

        let outerLayoutAfter = view.controller.currentLayout()
        let hoveredCellOuterAfter = try XCTUnwrap(TreeSheetsLayout.box(for: hoveredPath, in: outerLayoutAfter))
        let expectedOuterDoc = CGPoint(
            x: hoveredCellOuterAfter.x + hoveredFx * hoveredCellOuterAfter.w,
            y: hoveredCellOuterAfter.y + hoveredFy * hoveredCellOuterAfter.h
        )
        let actualScreenOuterAfter = view.controller.presentedCamera.documentToScreen(expectedOuterDoc)
        XCTAssertEqual(actualScreenOuterAfter.x, cursorViewPoint.x, accuracy: 0.25)
        XCTAssertEqual(actualScreenOuterAfter.y, cursorViewPoint.y, accuracy: 0.25)
    }

    // MARK: - 6. SwiftUI TreeSheetsMetalCanvas Bridge, Layout Caching, Keyboard Editing, Drag-Move/Copy, Links & Context Menu

    func testSwiftUICanvasBridgeLayoutCacheDoubleClickCaretDragMoveCopyLinksAndContextMenu() throws {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 3, defaultWidth: 24)
        sheet.root.modifyCell(at: [0]) { cell in
            cell.text = "Alpha Bravo"
        }
        sheet.root.modifyCell(at: [1]) { cell in
            cell.text = "DocsLink"
            cell.links = [TextLink(start: 0, length: 8, internalLink: false, target: "https://treesheets.example")]
        }
        sheet.root.modifyCell(at: [2]) { cell in
            cell.text = "JumpTarget"
            cell.links = [TextLink(start: 0, length: 10, internalLink: true, target: "DestinationCell")]
        }
        sheet.root.modifyCell(at: [8]) { cell in
            cell.text = "DestinationCell"
        }
        var subGrid = try Grid(cols: 1, rows: 1, defaultWidth: 20)
        subGrid[0, 0].text = "HiddenInsideFold"
        subGrid.folded = true
        sheet.root.modifyCell(at: [3]) { cell in
            cell.text = "FoldParent"
            cell.grid = subGrid
        }

        let doc = SheetDocument(doc: sheet, name: "bridge_test.cts")
        var openedExternalURL: String? = nil
        var config = CanvasHostConfiguration()
        config.viewOptions.hoverShadow = true

        // Mount SwiftUI `TreeSheetsMetalCanvas` inside an offscreen NSWindow via NSHostingView
        ensureAppInitialized()
        let hostingWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        hostingWindow.isReleasedWhenClosed = false
        defer { hostingWindow.close() }

        let swiftUICanvas = TreeSheetsMetalCanvas(
            document: doc,
            configuration: config,
            onOpenExternalLink: { _, url in openedExternalURL = url }
        )
        let hostingView = NSHostingView(rootView: swiftUICanvas)
        hostingView.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        hostingWindow.contentView = hostingView
        hostingWindow.layoutIfNeeded()

        func findMetalCanvasView(in root: NSView) -> MetalCanvasView? {
            if let match = root as? MetalCanvasView { return match }
            for sub in root.subviews {
                if let found = findMetalCanvasView(in: sub) { return found }
            }
            return nil
        }

        let view = try XCTUnwrap(findMetalCanvasView(in: hostingView))
        _ = hostingWindow.makeFirstResponder(view)
        let metalLayer = try XCTUnwrap(view.metalLayer)
        XCTAssertEqual(metalLayer.pixelFormat, .bgra8Unorm)
        XCTAssertTrue(metalLayer.framebufferOnly)
        view.renderNow()

        // 1. Verify LayoutBox cache does NOT recompute on hover or camera pan!
        let layout0 = view.controller.currentLayout()
        let countAfterInitialLayout = view.controller.layoutComputationCount
        let cell0Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: layout0))
        let cell1Box = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: layout0))

        _ = view.controller.updateHover(at: view.controller.presentedCamera.documentToScreen(CGPoint(x: cell0Box.frame.midX, y: cell0Box.frame.midY)))
        _ = view.controller.updateHover(at: view.controller.presentedCamera.documentToScreen(CGPoint(x: cell1Box.frame.midX, y: cell1Box.frame.midY)))
        view.controller.panBy(screenDeltaX: 18.0, screenDeltaY: -12.0)
        view.controller.panBy(screenDeltaX: -18.0, screenDeltaY: 12.0)
        _ = view.controller.buildRenderScene(caretVisible: true)
        XCTAssertEqual(view.controller.layoutComputationCount, countAfterInitialLayout, "Hover and pan must not recompute CoreText layout")

        // 2. Double-click inside cell [0] ("Alpha Bravo") at character index 6 ('B') selects word "Bravo" ([6, 11]),
        // and second single-click on already-selected cell [0] enters inline editing at exact clicked character [6, 6] (`Canvas.tsx` parity).
        let caret6DocRect = TreeSheetsLayout.caretRect(in: cell0Box, scalarIndex: 6, options: config.viewOptions)
        let clickAtB = CGPoint(x: caret6DocRect.minX + 1.0, y: caret6DocRect.midY)
        sendMouseClick(to: view, atDocumentPoint: clickAtB, clickCount: 2)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.caret.start, 6)
        XCTAssertEqual(doc.editing?.caret.end, 11)
        doc.finish(cancel: true)
        doc.choose(nil)

        sendMouseClick(to: view, atDocumentPoint: clickAtB, clickCount: 1)
        XCTAssertNil(doc.editing)
        sendMouseClick(to: view, atDocumentPoint: clickAtB, clickCount: 1)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.caret.start, 6)
        XCTAssertEqual(doc.editing?.caret.end, 6)

        // Verify characterIndex(for:) round-trips screen point back to UTF-16 index 6
        let screenRectAt6 = view.firstRect(forCharacterRange: NSRange(location: 6, length: 0), actualRange: nil)
        let roundTrippedIndex = view.characterIndex(for: NSPoint(x: screenRectAt6.minX + 1.0, y: screenRectAt6.midY))
        XCTAssertEqual(roundTrippedIndex, 6)

        // Option + Backspace (`deleteWordBackward:`) deletes "Alpha " or word before caret (`R031`)
        view.doCommand(by: #selector(NSStandardKeyBindingResponding.deleteWordBackward(_:)))
        doc.finish()

        // 3. External & Internal Hyperlink clicks (`upstream/src/document.h:1510-1520` C++ parity:
        //    plain click selects cell without opening link; Cmd+Click opens external/internal hyperlink!)
        let layout1 = view.controller.currentLayout()
        let link1Box = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: layout1))
        let link1Caret = TreeSheetsLayout.caretRect(in: link1Box, scalarIndex: 2, options: config.viewOptions)
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: link1Caret.minX + 2.0, y: link1Caret.midY))
        XCTAssertNil(openedExternalURL, "Plain click on link must select cell without opening external URL (upstream/src/document.h:1510-1520)")
        XCTAssertEqual(doc.onePath, [1])
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: link1Caret.minX + 2.0, y: link1Caret.midY), modifiers: [.command])
        XCTAssertEqual(openedExternalURL, "https://treesheets.example")

        let link2Box = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: layout1))
        let link2Caret = TreeSheetsLayout.caretRect(in: link2Box, scalarIndex: 2, options: config.viewOptions)
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: link2Caret.minX + 2.0, y: link2Caret.midY), modifiers: [.command])
        XCTAssertEqual(doc.onePath, [8], "Cmd+Click on internal hyperlink must jump selection to target cell (upstream/src/document.h:1510-1520)")

        // 4. Folded `+` badge click unfolds folded subgrid
        let foldBox = try XCTUnwrap(TreeSheetsLayout.box(for: [3], in: layout1))
        let badgeRect = try XCTUnwrap(TreeSheetsLayout.imageOrBadgeFrame(in: foldBox))
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: badgeRect.midX, y: badgeRect.midY))
        XCTAssertEqual(doc.doc.cell(at: [3])?.grid?.folded, false)

        // 5. Option + drag copies cell [8] ("DestinationCell") to cell [4] (R038)
        let layout2 = view.controller.currentLayout()
        let box8 = try XCTUnwrap(TreeSheetsLayout.box(for: [8], in: layout2))
        let box4 = try XCTUnwrap(TreeSheetsLayout.box(for: [4], in: layout2))
        sendMouseDrag(
            to: view,
            fromDocumentPoint: CGPoint(x: box8.frame.midX, y: box8.frame.midY),
            toDocumentPoint: CGPoint(x: box4.frame.midX, y: box4.frame.midY),
            steps: 5,
            modifiers: [.option]
        )
        XCTAssertEqual(doc.doc.cell(at: [8])?.text, "DestinationCell")
        XCTAssertEqual(doc.doc.cell(at: [4])?.text, "DestinationCell")

        // 6. Native Context Menu (`menu(for:)`) verification
        let winPt4 = view.windowPoint(forDocumentPoint: CGPoint(x: box4.frame.midX, y: box4.frame.midY))
        let rightClick = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: winPt4,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: hostingWindow.windowNumber,
                context: nil,
                eventNumber: 200,
                clickCount: 1,
                pressure: 1.0
            )
        )
        let contextMenu = try XCTUnwrap(view.menu(for: rightClick))
        let titles = contextMenu.items.map(\.title)
        XCTAssertTrue(titles.contains("Edit Text"))
        XCTAssertTrue(titles.contains("Bold"))
        XCTAssertTrue(titles.contains("Paste Style"))
        XCTAssertTrue(titles.contains("New Subgrid"))
        XCTAssertTrue(titles.contains("Hierarchy Swap"))
    }

    // MARK: - 7. Inline Wrapped Visual-Line Navigation (R032/R033), Split Cell (⌥⇧Return) & Shortcuts

    func testInlineWrappedVisualLinesSplitCellAndKeyboardShortcuts() throws {
        var sheet = Sheet.makeEmpty(cols: 1, rows: 3, defaultWidth: 6)
        sheet.root.modifyCell(at: [0]) { $0.text = "TopRow" }
        sheet.root.modifyCell(at: [1]) { $0.text = "Alpha Bravo" }
        sheet.root.modifyCell(at: [2]) { $0.text = "BottomRow" }

        let doc = SheetDocument(doc: sheet)
        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))

        var requestedCommands: [String] = []
        let delegate = ClosureMetalCanvasDelegate(
            onCommand: { _, cmdID, _ in requestedCommands.append(cmdID) }
        )
        let harness = mountOffscreenCanvas(document: doc, delegate: delegate)
        let view = harness.view
        defer { harness.window.close() }

        // Begin inline editing at start of second wrapped visual line ("Bravo", offset 6)
        doc.begin(.offset(6))
        XCTAssertNotNil(doc.editing)

        // R032: Up from second visual line moves caret up to first visual line while staying in inline edit mode!
        view.doCommand(by: #selector(NSStandardKeyBindingResponding.moveUp(_:)))
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.caret.start, 0)

        // Up again past the FIRST visual line commits inline edit and moves grid selection UP!
        // With `thin == true` (default), 1st Up lands on thin insertion line (y: 1, h: 0), 2nd Up lands on cell (0, 0).
        view.doCommand(by: #selector(NSStandardKeyBindingResponding.moveUp(_:)))
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))

        view.doCommand(by: #selector(NSStandardKeyBindingResponding.moveUp(_:)))
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        // Cmd+B toggles Bold on row 0, Cmd+Z undoes, Shift+Cmd+Z redoes
        sendKeyDown(to: view, characters: "b", keyCode: 11, modifiers: [.command])
        XCTAssertEqual(doc.styleState(for: .bold), .on)

        sendKeyDown(to: view, characters: "z", keyCode: 6, modifiers: [.command])
        XCTAssertEqual(doc.styleState(for: .bold), .off)

        sendKeyDown(to: view, characters: "Z", charactersIgnoringModifiers: "z", keyCode: 6, modifiers: [.command, .shift])
        XCTAssertEqual(doc.styleState(for: .bold), .on)

        // Cmd+F forwards "FIND" and Option+Cmd+F forwards "REPLACE" to delegate
        sendKeyDown(to: view, characters: "f", keyCode: 3, modifiers: [.command])
        sendKeyDown(to: view, characters: "ƒ", charactersIgnoringModifiers: "f", keyCode: 3, modifiers: [.command, .option])
        XCTAssertEqual(requestedCommands, ["FIND", "REPLACE"])

        // Select row 2 ("BottomRow"), edit at offset 6, press Option+Shift+Return to SPLITCELL into 2 side-by-side cells!
        doc.choose(GridSelection(grid: [], x: 0, y: 2, w: 1, h: 1))
        doc.begin(.offset(6))
        sendKeyDown(to: view, characters: "\r", keyCode: 36, modifiers: [.option, .shift])
        let splitSubgrid = try XCTUnwrap(doc.doc.cell(at: [2])?.grid)
        XCTAssertEqual(splitSubgrid.cols, 2)
        XCTAssertEqual(splitSubgrid.cells[0].text, "Bottom")
        XCTAssertEqual(splitSubgrid.cells[1].text, "Row")
    }

    // MARK: - 8. Saved Per-(Document, ViewPath) Camera Offset, Reveal-Selection, Wheel Resize & Cmd+Drag Move (R038)

    func testSavedCameraOffsetPerTabRevealSelectionWheelResizeAndCmdDragMove() throws {
        // Large 12x35 sheet (> 1600x700 pt) larger than 600x400 viewport in both axes so scrolling & revealSelection are exercised
        var bigSheet = Sheet.makeEmpty(cols: 12, rows: 35, defaultWidth: 28)
        for i in 0..<(12 * 35) {
            bigSheet.root.modifyCell(at: [i]) { $0.text = "Wide_Column_Entry_\(i)" }
        }
        let docA = SheetDocument(doc: bigSheet, name: "docA.cts")
        let docB = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 3), name: "docB.cts")

        var config = CanvasHostConfiguration()
        config.viewOptions.centered = false
        let harness = mountOffscreenCanvas(
            document: docA,
            configuration: config,
            size: NSSize(width: 600, height: 400)
        )
        let view = harness.view
        defer { harness.window.close() }

        // Scroll docA down and right
        view.controller.scrollBy(dx: 120.0, dy: 210.0, animated: false)
        let savedDocACamera = view.controller.targetCamera
        XCTAssertEqual(savedDocACamera.panX, -120.0, accuracy: 0.5)
        XCTAssertEqual(savedDocACamera.panY, -210.0, accuracy: 0.5)

        // Switch canvas to docB -> camera resets for docB
        view.applyHostUpdate(document: docB, configuration: config, delegate: harness.delegate)
        XCTAssertEqual(view.controller.targetCamera.panX, 0.0, accuracy: 0.5)
        XCTAssertEqual(view.controller.targetCamera.panY, 0.0, accuracy: 0.5)

        // Switch back to docA -> exact saved scroll offset is restored!
        view.applyHostUpdate(document: docA, configuration: config, delegate: harness.delegate)
        XCTAssertEqual(view.controller.targetCamera.panX, savedDocACamera.panX, accuracy: 0.5)
        XCTAssertEqual(view.controller.targetCamera.panY, savedDocACamera.panY, accuracy: 0.5)

        // Select bottom-right cell (col 11, row 34) offscreen -> revealSelection() pans camera so cell is visible!
        docA.choose(GridSelection(grid: [], x: 11, y: 34, w: 1, h: 1))
        view.controller.revealSelection(animated: false)
        let layoutA = view.controller.currentLayout()
        let lastCellBox = try XCTUnwrap(TreeSheetsLayout.box(for: [34 * 12 + 11], in: layoutA))
        let lastCellScreenRect = view.controller.targetCamera.documentToScreen(lastCellBox.frame)
        XCTAssertGreaterThanOrEqual(lastCellScreenRect.minX, 0.0)
        XCTAssertLessThanOrEqual(lastCellScreenRect.maxX, 600.0)
        XCTAssertGreaterThanOrEqual(lastCellScreenRect.minY, 0.0)
        XCTAssertLessThanOrEqual(lastCellScreenRect.maxY, 400.0)

        // Option + scrollWheel resizes column width; releasing Option ends resize cleanly
        docA.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        view.controller.revealSelection(animated: false)
        let widthBeforeWheel = try XCTUnwrap(docA.doc.root.grid?.widths[0])
        let wheelOutcome = view.controller.handleScrollWheel(
            deltaX: 0.0,
            deltaY: 6.0,
            hasPreciseDeltas: false,
            modifiers: [.option],
            at: CGPoint(x: 50, y: 50)
        )
        XCTAssertEqual(wheelOutcome, .resizedWidth)
        XCTAssertGreaterThan(docA.doc.root.grid?.widths[0] ?? 0, widthBeforeWheel)
        XCTAssertTrue(view.controller.handleModifierFlagsChanged([]))

        // Cmd + drag moves cell [0] ("Wide_Column_Entry_0") into cell [1] (R038)
        let refreshedLayout = view.controller.currentLayout()
        let box0 = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: refreshedLayout))
        let box1 = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: refreshedLayout))
        sendMouseDrag(
            to: view,
            fromDocumentPoint: CGPoint(x: box0.frame.midX, y: box0.frame.midY),
            toDocumentPoint: CGPoint(x: box1.frame.midX, y: box1.frame.midY),
            steps: 5,
            modifiers: [.command]
        )
        XCTAssertEqual(docA.doc.cell(at: [1])?.text, "Wide_Column_Entry_0")
    }

    // MARK: - 9. Wave 11: MetalCanvasView Clipboard/Shortcut Routing, Standalone Fallback & Zero Alt+Shift Text Corruption

    func testWave11MetalCanvasClipboardShortcutRoutingAndZeroAltShiftTextCorruption() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 90)
        sheet.root.modifyCell(at: [0]) {
            $0.text = "Alpha"
            $0.background = 0xffccaa
            $0.size = -4
        }
        sheet.root.modifyCell(at: [1]) {
            $0.text = "Beta"
        }
        let doc = SheetDocument(doc: sheet, name: "wave11.cts")
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        // Part A: With command-handling delegate attached, verify exact command IDs for `⌘X`, `⌘⇧X`, `⌘C`, `⌘⌥C`, `⌘⇧C`, `⌘V`, `⌘⇧V`, `⌘⌥V`, `⌘⇧S`, and `⌥⇧C/T/B/I`
        var delegated: [String] = []
        let recordingDelegate = ClosureMetalCanvasDelegate(
            onCommand: { _, cmdID, _ in delegated.append(cmdID) }
        )
        let delegatedHarness = mountOffscreenCanvas(document: doc, delegate: recordingDelegate)
        let delegatedView = delegatedHarness.view
        defer { delegatedHarness.window.close() }

        sendKeyDown(to: delegatedView, characters: "x", keyCode: 7, modifiers: [.command])
        sendKeyDown(to: delegatedView, characters: "X", charactersIgnoringModifiers: "x", keyCode: 7, modifiers: [.command, .shift])
        sendKeyDown(to: delegatedView, characters: "c", keyCode: 8, modifiers: [.command])
        sendKeyDown(to: delegatedView, characters: "ç", charactersIgnoringModifiers: "c", keyCode: 8, modifiers: [.command, .option])
        sendKeyDown(to: delegatedView, characters: "C", charactersIgnoringModifiers: "c", keyCode: 8, modifiers: [.command, .shift])
        sendKeyDown(to: delegatedView, characters: "v", keyCode: 9, modifiers: [.command])
        sendKeyDown(to: delegatedView, characters: "V", charactersIgnoringModifiers: "v", keyCode: 9, modifiers: [.command, .shift])
        sendKeyDown(to: delegatedView, characters: "√", charactersIgnoringModifiers: "v", keyCode: 9, modifiers: [.command, .option])
        sendKeyDown(to: delegatedView, characters: "S", charactersIgnoringModifiers: "s", keyCode: 1, modifiers: [.command, .shift])
        sendKeyDown(to: delegatedView, characters: "Ç", keyCode: 8, modifiers: [.option, .shift])
        sendKeyDown(to: delegatedView, characters: "ˇ", keyCode: 17, modifiers: [.option, .shift])
        sendKeyDown(to: delegatedView, characters: "ı", keyCode: 11, modifiers: [.option, .shift])
        sendKeyDown(to: delegatedView, characters: "ˆ", keyCode: 34, modifiers: [.option, .shift])

        XCTAssertEqual(
            delegated,
            [
                "CUT", "TOGGLECHECK",
                "COPY", "COPYWI", "RESETCOLOR",
                "PASTE", "PASTESTYLE", "PASTETSV",
                "RESETSIZE",
                "LASTCELLCOLOR", "LASTTEXTCOLOR", "LASTBORDCOLOR", "LASTIMAGE"
            ]
        )
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "Alpha", "⌥⇧C/T/B/I must never insert Ç/ˇ/ı/ˆ into the cell")

        // Part B: Standalone fallback (`delegate == nil`) executes `⌘⇧C` (`RESETCOLOR`), `⌘⇧X` (`TOGGLECHECK`), `⌘⇧S` (`RESETSIZE`),
        // `⌘T` / `⌘⌥T` / `⌘⇧T` (`STRIKETHROUGH` / `TT` / `TRANSPOSE`), `⌘G` (`ENTERGRID`), `⌥⇧I` (`repeatLastPicture`),
        // and keeps collapsed-caret inline `⌘X` as a safe no-op!
        let standaloneHarness = mountOffscreenCanvas(document: doc) // default ClosureMetalCanvasDelegate has `onCommand == nil`
        let standaloneView = standaloneHarness.view
        standaloneView.delegate = nil
        defer { standaloneHarness.window.close() }

        // Collapsed caret inline `⌘X` must NOT cut/erase the whole cell!
        doc.begin(.end)
        XCTAssertEqual(doc.editing?.caret.start, 5)
        XCTAssertEqual(doc.editing?.caret.end, 5)
        sendKeyDown(to: standaloneView, characters: "x", keyCode: 7, modifiers: [.command])
        XCTAssertNotNil(doc.editing, "Collapsed caret ⌘X in inline editing must remain a no-op")
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "Alpha")

        // `⌘⇧C` (`RESETCOLOR`), `⌘⇧X` (`TOGGLECHECK`), `⌘⇧S` (`RESETSIZE`) work even while inline editing (`main.tsx:68`)
        sendKeyDown(to: standaloneView, characters: "C", charactersIgnoringModifiers: "c", keyCode: 8, modifiers: [.command, .shift])
        XCTAssertEqual(doc.doc.cell(at: [0])?.background, 0xffffff)
        sendKeyDown(to: standaloneView, characters: "S", charactersIgnoringModifiers: "s", keyCode: 1, modifiers: [.command, .shift])
        XCTAssertEqual(doc.doc.cell(at: [0])?.size, 0)
        sendKeyDown(to: standaloneView, characters: "X", charactersIgnoringModifiers: "x", keyCode: 7, modifiers: [.command, .shift])
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "☐ Alpha")

        // `⌘T` (`STRIKETHROUGH`), `⌘⌥T` (`TT`), `⌘G` (`ENTERGRID`), `⌘⇧T` (`TRANSPOSE`)
        sendKeyDown(to: standaloneView, characters: "t", keyCode: 17, modifiers: [.command])
        XCTAssertEqual(doc.styleState(for: .strikethrough), .on)
        sendKeyDown(to: standaloneView, characters: "†", charactersIgnoringModifiers: "t", keyCode: 17, modifiers: [.command, .option])
        XCTAssertEqual(doc.styleState(for: .fixed), .on)

        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        sendKeyDown(to: standaloneView, characters: "g", keyCode: 5, modifiers: [.command])
        XCTAssertEqual(doc.onePath, [1, 0], "Standalone ⌘G must execute ENTERGRID")

        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        sendKeyDown(to: standaloneView, characters: "T", charactersIgnoringModifiers: "t", keyCode: 17, modifiers: [.command, .shift])
        XCTAssertEqual(doc.doc.root.grid?.cols, 1)
        XCTAssertEqual(doc.doc.root.grid?.rows, 2)

        // Standalone `⌥⇧I` (`LASTIMAGE`) repeats `lastInsertedPicture` without typing `"ˆ"`
        let pixels: [UInt8] = [255, 0, 0, 255]
        let png1x1 = try TreeSheetsImageResampler.encode(try RGBAPixelBuffer(width: 1, height: 1, data: pixels), format: .png)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.putPicture(Picture(format: .png, scale: 1.0, bytes: png1x1))
        XCTAssertEqual(doc.doc.cell(at: [0])?.image, 0)

        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))
        sendKeyDown(to: standaloneView, characters: "ˆ", keyCode: 34, modifiers: [.option, .shift])
        XCTAssertEqual(doc.doc.cell(at: [1])?.image, 0)
        XCTAssertEqual(doc.doc.cell(at: [1])?.text, "Beta", "Standalone ⌥⇧I must repeat last picture without corrupting text")
    }
}
