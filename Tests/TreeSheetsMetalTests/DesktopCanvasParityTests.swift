import AppKit
import CoreGraphics
import Metal
import QuartzCore
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

private typealias Picture = TreeSheetsCore.Picture

@MainActor
final class DesktopCanvasParityTests: XCTestCase {

    // MARK: - Offscreen Window, Synthetic Event & Pixel Inspection Helpers

    private struct CanvasHarness {
        let window: NSWindow
        let view: MetalCanvasView
        let delegate: ClosureMetalCanvasDelegate
    }

    private struct RGBAPixel {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    private struct PixelBuffer {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(cgImage: CGImage) {
            let w = cgImage.width
            let h = cgImage.height
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            buf.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress,
                   let ctx = CGContext(
                       data: base,
                       width: w,
                       height: h,
                       bitsPerComponent: 8,
                       bytesPerRow: w * 4,
                       space: cs,
                       bitmapInfo: info
                   ) {
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
            self.width = w
            self.height = h
            self.bytes = buf
        }

        func pixel(x: Int, y: Int) -> RGBAPixel {
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, y))
            let idx = (cy * width + cx) * 4
            return RGBAPixel(r: bytes[idx], g: bytes[idx + 1], b: bytes[idx + 2], a: bytes[idx + 3])
        }

        func pixels(inDocRect rect: CGRect, scale: CGFloat) -> [RGBAPixel] {
            let minX = max(0, Int(floor(rect.minX * scale)))
            let maxX = min(width - 1, Int(ceil(rect.maxX * scale)))
            let minY = max(0, Int(floor(rect.minY * scale)))
            let maxY = min(height - 1, Int(ceil(rect.maxY * scale)))
            guard minX <= maxX, minY <= maxY else { return [] }
            var out: [RGBAPixel] = []
            for y in minY...maxY {
                for x in minX...maxX {
                    out.append(pixel(x: x, y: y))
                }
            }
            return out
        }
    }

    private func mountOffscreenCanvas(
        document: SheetDocument,
        configuration: CanvasHostConfiguration = CanvasHostConfiguration(),
        size: NSSize = NSSize(width: 960, height: 640),
        delegate explicitDelegate: ClosureMetalCanvasDelegate? = nil
    ) -> CanvasHarness {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false

        let delegate = explicitDelegate ?? ClosureMetalCanvasDelegate()
        let view = MetalCanvasView(
            frame: NSRect(origin: .zero, size: size),
            document: document,
            configuration: configuration,
            delegate: delegate
        )
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.layoutIfNeeded()
        _ = window.makeFirstResponder(view)
        view.controller.stopCameraAnimationImmediately()
        view.renderNow()
        return CanvasHarness(window: window, view: view, delegate: delegate)
    }

    private func makeSolidImageData(
        width: Int,
        height: Int,
        format: PictureFormat,
        red: UInt8 = 64,
        green: UInt8 = 148,
        blue: UInt8 = 224
    ) throws -> Data {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for p in 0..<(width * height) {
            rgba[p * 4] = red
            rgba[p * 4 + 1] = green
            rgba[p * 4 + 2] = blue
            rgba[p * 4 + 3] = 255
        }
        let buffer = try RGBAPixelBuffer(width: width, height: height, data: rgba)
        return try TreeSheetsImageResampler.encode(buffer, format: format, jpegQuality: 0.9)
    }

    private func sendMouseClick(
        to view: MetalCanvasView,
        atDocumentPoint docPoint: CGPoint,
        modifiers: NSEvent.ModifierFlags = [],
        clickCount: Int = 1,
        holdDuration: TimeInterval = 0.01
    ) {
        let winPt = view.windowPoint(forDocumentPoint: docPoint)
        let now = ProcessInfo.processInfo.systemUptime
        let winNum = view.window?.windowNumber ?? 0
        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: winPt,
            modifierFlags: modifiers,
            timestamp: now,
            windowNumber: winNum,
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
            timestamp: now + holdDuration,
            windowNumber: winNum,
            context: nil,
            eventNumber: 1,
            clickCount: clickCount,
            pressure: 0.0
        ) {
            view.mouseUp(with: up)
        }
    }

    private func sendMouseDragInView(
        to view: MetalCanvasView,
        fromViewPoint startPt: CGPoint,
        toViewPoint endPt: CGPoint,
        steps: Int = 6,
        modifiers: NSEvent.ModifierFlags = [],
        release: Bool = true
    ) {
        let startLocal = NSPoint(x: startPt.x, y: view.bounds.height - startPt.y)
        let endLocal = NSPoint(x: endPt.x, y: view.bounds.height - endPt.y)
        let startWin = view.convert(startLocal, to: nil)
        let endWin = view.convert(endLocal, to: nil)
        let winNum = view.window?.windowNumber ?? 0
        var ts = ProcessInfo.processInfo.systemUptime

        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: startWin,
            modifierFlags: modifiers,
            timestamp: ts,
            windowNumber: winNum,
            context: nil,
            eventNumber: 20,
            clickCount: 1,
            pressure: 1.0
        ) {
            view.mouseDown(with: down)
        }

        let total = max(1, steps)
        for i in 1...total {
            ts += 0.008
            let f = CGFloat(i) / CGFloat(total)
            let pt = NSPoint(
                x: startWin.x + (endWin.x - startWin.x) * f,
                y: startWin.y + (endWin.y - startWin.y) * f
            )
            if let drag = NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: pt,
                modifierFlags: modifiers,
                timestamp: ts,
                windowNumber: winNum,
                context: nil,
                eventNumber: 20 + i,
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
                eventNumber: 40,
                clickCount: 1,
                pressure: 0.0
            ) {
                view.mouseUp(with: up)
            }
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
        let cam = view.controller.presentedCamera
        sendMouseDragInView(
            to: view,
            fromViewPoint: cam.documentToScreen(startDoc),
            toViewPoint: cam.documentToScreen(endDoc),
            steps: steps,
            modifiers: modifiers,
            release: release
        )
    }

    private func sendKeyDown(
        to view: MetalCanvasView,
        characters: String,
        charactersIgnoringModifiers: String? = nil,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = []
    ) {
        let unmod = charactersIgnoringModifiers ?? characters
        guard let ev = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: unmod,
            isARepeat: false,
            keyCode: keyCode
        ) else {
            XCTFail("Failed to synthesize NSEvent keyCode \(keyCode)")
            return
        }
        view.keyDown(with: ev)
    }

    private func formatPath(_ p: CellPath) -> String {
        "[" + p.map(String.init).joined(separator: ", ") + "]"
    }

    private func zoomReportSnapshot(for doc: SheetDocument) -> String {
        let v = formatPath(doc.doc.view)
        let selPath = (try? doc.doc.selectedPath()) ?? []
        let s = formatPath(selPath)
        let a = (doc.doc.cell(at: [0])?.grid?.folded == true) ? "true" : "false"
        let b = (doc.doc.cell(at: [0, 0])?.grid?.folded == true) ? "true" : "false"
        let m = doc.dirty ? "true" : "false"
        return "\(v)/\(s)/\(a),\(b)/\(m)"
    }

    // MARK: - 1. Exact 9-Checkpoint Zoom, Auto-Unfold, `zoomTiny` & Folded `+` Badge Peek/Click (`desktop-zoom.ts`)

    func testDesktopZoomNineCheckpointsAutoUnfoldZoomTinyAndFoldBadgePeekClick() throws {
        var foldedSheet = Sheet.makeEmpty(cols: 3, rows: 1)
        for i in 0..<3 {
            foldedSheet.root.modifyCell(at: [i]) { cell in
                cell.text = "Group \(i)"
                var sub = try! Grid(cols: 2, rows: 1, styleCell: cell)
                sub.folded = (i == 0)
                for sIdx in 0..<2 {
                    sub.cells[sIdx].text = "Section"
                    var leafGrid = try! Grid(cols: 2, rows: 1, styleCell: sub.cells[sIdx])
                    leafGrid.folded = (i == 0)
                    leafGrid.cells[0].text = "Front"
                    leafGrid.cells[1].text = "Back"
                    sub.cells[sIdx].grid = leafGrid
                }
                cell.grid = sub
            }
        }

        var deepCursor: CellPath = [2]
        for level in 0..<9 {
            deepCursor.append(0)
            let currentPath = deepCursor
            foldedSheet.root.modifyCell(at: currentPath) { cell in
                cell.text = "Level \(level)"
                cell.grid = try! Grid(cols: 2, rows: 1, styleCell: cell)
            }
        }
        let deepPath = deepCursor + [0] // [2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        foldedSheet.root.modifyCell(at: deepPath) { $0.text = "Deep" }
        foldedSheet.selection = GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1)

        let doc = SheetDocument(doc: foldedSheet, name: "folded.cts")
        let harness = mountOffscreenCanvas(document: doc)
        let view = harness.view
        defer { harness.window.close() }

        let deepStr = formatPath(deepPath)

        // Checkpoint 1: initial open state
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[]/[2]/true,true/false")
        view.renderNow()

        // Checkpoint 2: selecting [0, 0, 1] inside folded [0] and [0, 0] BEFORE draw/reconcile keeps true,true
        doc.choose(doc.doc.selectionFor(path: [0, 0, 1]))
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[]/[0, 0, 1]/true,true/false")

        // Checkpoint 3: canvas draw/layout automatically unfolds folded ancestors without dirtying document!
        view.renderNow()
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[]/[0, 0, 1]/false,false/false")

        // Checkpoint 4: fold [0] & [0,0] via undoable change, select [0], zoom(1) -> [0]/[0, 0]/true,true/true
        doc.change {
            doc.doc.root.modifyCell(at: [0]) { $0.grid?.folded = true }
            doc.doc.root.modifyCell(at: [0, 0]) { $0.grid?.folded = true }
        }
        doc.choose(doc.doc.selectionFor(path: [0]))
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[0]/[0, 0]/true,true/true")
        view.renderNow()

        // Checkpoint 5: zoom to root -> []/[0]/true,true/true (folded view root children stay folded!)
        _ = doc.zoom(0, fromRoot: true)
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[]/[0]/true,true/true")
        view.renderNow()

        // Checkpoint 6: select_range((0,0), (2,1)) inside folded [0, 0] -> true,true before draw
        doc.choose(GridSelection(grid: [0, 0], x: 0, y: 0, w: 2, h: 1))
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[]/[0, 0, 0]/true,true/true")

        // Checkpoint 7: canvas draw automatically unfolds [0] and [0, 0] -> false,false
        view.renderNow()
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[]/[0, 0, 0]/false,false/true")

        // Checkpoint 8: select 10-level deepPath -> []/deepPath before draw
        doc.choose(doc.doc.selectionFor(path: deepPath))
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[]/\(deepStr)/false,false/true")

        // Checkpoint 9: canvas draw advances doc.view to [2] via zoomTiny!
        view.renderNow()
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[2]/\(deepStr)/false,false/true")
        // Re-rendering without changing selection must keep view stable at [2]
        view.renderNow()
        XCTAssertEqual(zoomReportSnapshot(for: doc), "[2]/\(deepStr)/false,false/true")

        // Search jump R099 (`findNext`) zooms deep tiny match all the way inward until non-tiny!
        _ = doc.zoom(0, fromRoot: true)
        doc.choose(doc.doc.selectionFor(path: [0]))
        view.renderNow()
        let foundPath = doc.findNext(term: "Deep", viewOptions: view.configuration.viewOptions)
        XCTAssertEqual(foundPath, deepPath)
        let zoomedDeepLayout = view.controller.currentLayout()
        let deepBoxAfterFind = try XCTUnwrap(TreeSheetsLayout.box(for: deepPath, in: zoomedDeepLayout))
        XCTAssertFalse(deepBoxAfterFind.tiny, "R099: Search jump must advance doc.view until target cell is no longer tiny")

        // Folded `+` badge: >= 500ms hold peeks while held and re-folds on release (0 undo mutation),
        // whereas < 500ms click permanently unfolds via undoable transaction!
        _ = doc.zoom(0, fromRoot: true)
        doc.change {
            doc.doc.root.modifyCell(at: [1]) { $0.grid?.folded = true }
        }
        view.renderNow()
        let revBeforePeek = doc.revision
        let layoutWithFold = view.controller.currentLayout()
        let cell1FoldBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: layoutWithFold))
        let badgeFrame = try XCTUnwrap(TreeSheetsLayout.imageOrBadgeFrame(in: cell1FoldBox))
        let badgeViewPt = view.controller.presentedCamera.documentToScreen(
            CGPoint(x: badgeFrame.midX, y: badgeFrame.midY)
        )

        let downOutcome = view.controller.handlePointerDown(
            at: badgeViewPt,
            modifiers: [],
            clickCount: 1,
            isSpacePressed: false,
            timestamp: 100.0
        )
        XCTAssertEqual(downOutcome, .startedFoldPeek)
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.folded, false, "While held, folded + badge must peek unfolded")

        // Release after 0.65s (>= 500ms) -> re-folds without adding undo step!
        let peekRelease = view.controller.handlePointerUp(at: badgeViewPt, timestamp: 100.65)
        XCTAssertEqual(peekRelease, .finishedFoldPeek(mutated: false))
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.folded, true)
        XCTAssertEqual(doc.revision, revBeforePeek)

        // Short click (< 500ms: 0.10s) -> permanently unfolds and is undoable!
        _ = view.controller.handlePointerDown(
            at: badgeViewPt,
            modifiers: [],
            clickCount: 1,
            isSpacePressed: false,
            timestamp: 200.0
        )
        let clickRelease = view.controller.handlePointerUp(at: badgeViewPt, timestamp: 200.10)
        XCTAssertEqual(clickRelease, .finishedFoldPeek(mutated: true))
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.folded, false)
        XCTAssertGreaterThan(doc.revision, revBeforePeek)
        doc.undo()
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.folded, true)
    }

    // MARK: - 2. Cumulative Wheel, `ZOOMSCR`, Pinch `1.4` Ratio, Pointer Anchor, Overscroll & Leading-Edge Scroll (`desktop-zoom.ts`)

    func testDesktopZoomCumulativeWheelThresholdsZoomScrPinchPointerAnchorAndModifiers() throws {
        var chapters = Sheet.makeEmpty(cols: 3, rows: 1)
        chapters.root.modifyCell(at: [0]) { chapter in
            chapter.text = "读书会"
            var g1 = try! Grid(cols: 1, rows: 1)
            g1.cells[0].text = "阅读清单"
            var g2 = try! Grid(cols: 1, rows: 1)
            g2.cells[0].background = 0xbdedae
            g2.cells[0].text = "书目"
            var g3 = try! Grid(cols: 1, rows: 1)
            g3.cells[0].text = "印刷说明"
            g2.cells[0].grid = g3
            g1.cells[0].grid = g2
            chapter.grid = g1
        }
        chapters.root.modifyCell(at: [1]) { next in
            next.text = "下一章"
            next.grid = try! Grid(cols: 1, rows: 1, styleCell: next)
        }
        chapters.root.modifyCell(at: [2]) { other in
            other.text = "其他安排"
        }

        let doc = SheetDocument(doc: chapters, name: "chapters.cts")
        doc.choose(doc.doc.selectionFor(path: [0, 0, 0]))

        var config = CanvasHostConfiguration()
        config.zoomWheel = false
        config.hoverZoom = false
        let harness = mountOffscreenCanvas(document: doc, configuration: config)
        let view = harness.view
        defer { harness.window.close() }

        // Place cursor directly over unrelated cell [1] ("下一章") — with hoverZoom == false, zooming MUST keep [0,0,0]!
        let initialLayout = view.controller.currentLayout()
        let cell1Box = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: initialLayout))
        let cursorOverCell1 = view.controller.presentedCamera.documentToScreen(
            CGPoint(x: cell1Box.frame.midX, y: cell1Box.frame.midY)
        )

        // Cumulative Cmd+wheel ticks (unit = 100): -20 + -30 = -50 -> stays at []; -50 crosses -100 -> [0]
        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -20, modifiers: [.command], at: cursorOverCell1),
            .none
        )
        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -30, modifiers: [.command], at: cursorOverCell1),
            .none
        )
        XCTAssertEqual(doc.doc.view, [])

        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -50, modifiers: [.command], at: cursorOverCell1),
            .zoomed
        )
        XCTAssertEqual(doc.doc.view, [0])

        // -200 advances 2 levels -> [0, 0, 0] ("书目")
        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -200, modifiers: [.command], at: cursorOverCell1),
            .zoomed
        )
        XCTAssertEqual(doc.doc.view, [0, 0, 0])
        XCTAssertEqual(doc.doc.cell(at: doc.doc.view)?.text, "书目")

        // +300 zooms 3 levels back out to []
        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: 300, modifiers: [.command], at: cursorOverCell1),
            .zoomed
        )
        XCTAssertEqual(doc.doc.view, [])

        // Enable ZOOMSCR (`zoomWheel = true`): plain vertical wheel zooms, Cmd+wheel scrolls, horizontal deltaX never zooms!
        config.zoomWheel = true
        view.configuration = config
        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -100, modifiers: [], at: cursorOverCell1),
            .zoomed
        )
        XCTAssertEqual(doc.doc.view, [0])

        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: 100, modifiers: [.command], at: cursorOverCell1),
            .panned
        )
        XCTAssertEqual(doc.doc.view, [0], "Cmd+wheel must scroll rather than zoom when zoomWheel is enabled")

        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaX: 120, deltaY: 0, modifiers: [], at: cursorOverCell1),
            .panned
        )
        XCTAssertEqual(doc.doc.view, [0], "Horizontal wheel deltaX must never zoom")

        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: 100, modifiers: [], at: cursorOverCell1),
            .zoomed
        )
        XCTAssertEqual(doc.doc.view, [])

        // Trackpad pinch native 1.4 ratio: 1.2x (< 1.4x) stays [], 1.7x zooms to [0], 1/1.7 zooms back to []
        let centerPt = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        XCTAssertFalse(view.controller.handleMagnify(magnification: 0.2, at: centerPt, phase: [.began, .ended], animated: false))
        XCTAssertEqual(doc.doc.view, [])
        XCTAssertTrue(view.controller.handleMagnify(magnification: 0.7, at: centerPt, phase: [.began, .ended], animated: false))
        XCTAssertEqual(doc.doc.view, [0])
        XCTAssertTrue(view.controller.handleMagnify(magnification: (1.0 / 1.7) - 1.0, at: centerPt, phase: [.began, .ended], animated: false))
        XCTAssertEqual(doc.doc.view, [])

        // Pointer-anchored hoverZoom: (0.43, 0.58) inside [0, 0, 0] stays locked under pointer across zoom,
        // and overscroll offset is consumed smoothly by horizontal wheel & middle-drag pan before moving scrollbars!
        config.zoomWheel = false
        config.hoverZoom = true
        view.configuration = config

        let rootLayoutBeforeAnchor = view.controller.currentLayout()
        let leafBefore = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 0, 0], in: rootLayoutBeforeAnchor))
        let anchorScreenBefore = view.controller.presentedCamera.documentToScreen(
            CGPoint(x: leafBefore.x + leafBefore.w * 0.43, y: leafBefore.y + leafBefore.h * 0.58)
        )

        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -100, modifiers: [.command], at: anchorScreenBefore, animated: false),
            .zoomed
        )
        XCTAssertEqual(doc.doc.view, [0])
        let layoutAfterAnchor = view.controller.currentLayout()
        let leafAfter = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 0, 0], in: layoutAfterAnchor))
        let anchorScreenAfter = view.controller.presentedCamera.documentToScreen(
            CGPoint(x: leafAfter.x + leafAfter.w * 0.43, y: leafAfter.y + leafAfter.h * 0.58)
        )
        let drift = hypot(anchorScreenAfter.x - anchorScreenBefore.x, anchorScreenAfter.y - anchorScreenBefore.y)
        XCTAssertLessThan(drift, 1.5, "Anchored cell fraction (0.43, 0.58) must stay stationary under cursor")

        let anchoredOverscrollX = Double(view.controller.overscrollOffset.x)
        if abs(anchoredOverscrollX) > 30.0 {
            let sign = anchoredOverscrollX > 0 ? 1.0 : -1.0
            _ = view.controller.handleDOMWheel(deltaX: 18.0 * sign, deltaY: 0.0, at: anchorScreenBefore)
            XCTAssertEqual(Double(view.controller.overscrollOffset.x), anchoredOverscrollX - 18.0 * sign, accuracy: 0.5)

            view.controller.beginMiddlePan(at: anchorScreenBefore)
            _ = view.controller.handlePointerDragged(
                at: CGPoint(x: anchorScreenBefore.x - CGFloat(12.0 * sign), y: anchorScreenBefore.y)
            )
            _ = view.controller.handlePointerUp(
                at: CGPoint(x: anchorScreenBefore.x - CGFloat(12.0 * sign), y: anchorScreenBefore.y)
            )
            XCTAssertEqual(Double(view.controller.overscrollOffset.x), anchoredOverscrollX - 30.0 * sign, accuracy: 0.5)

            _ = view.controller.handleDOMWheel(deltaX: 1000.0 * sign, deltaY: 0.0, at: anchorScreenBefore)
            XCTAssertEqual(Double(view.controller.overscrollOffset.x), 0.0, accuracy: 0.01)
        }

        // Zoom out & test wheel modifiers: Alt+Cmd (non-recursive width), Alt (recursive width) + 1-step UNDO,
        // Shift+Cmd (non-recursive text size), and Cmd+Shift+Alt (global baseSize)!
        _ = doc.zoom(-1)
        config.hoverZoom = false
        view.configuration = config
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        view.renderNow()

        func columnWidthsSnapshot() -> String {
            let rootW = doc.doc.root.grid!.widths
            let sub0W = doc.doc.cell(at: [0])!.grid!.widths[0]
            return "\(rootW[0]),\(rootW[1]),\(rootW[2]),\(sub0W)"
        }
        func relativeSizesSnapshot() -> String {
            let paths: [CellPath] = [[0], [1], [2], [0, 0]]
            return paths.map { String(-(doc.doc.cell(at: $0)?.size ?? 0)) }.joined(separator: ",")
        }

        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -200, modifiers: [.option, .command], at: centerPt),
            .resizedWidth
        )
        XCTAssertEqual(columnWidthsSnapshot(), "90,90,80,80")

        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -100, modifiers: [.option], at: centerPt),
            .resizedWidth
        )
        XCTAssertEqual(columnWidthsSnapshot(), "95,95,80,85")

        doc.undo()
        XCTAssertEqual(columnWidthsSnapshot(), "80,80,80,80")

        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -200, modifiers: [.shift, .command], at: centerPt),
            .resizedText
        )
        XCTAssertEqual(relativeSizesSnapshot(), "2,2,0,0")

        let originalBaseSize = view.controller.configuration.viewOptions.baseSize
        XCTAssertEqual(
            view.controller.handleDOMWheel(deltaY: -200, modifiers: [.command, .shift, .option], at: centerPt),
            .adjustedFontSize(2)
        )
        XCTAssertEqual(view.controller.configuration.viewOptions.baseSize, originalBaseSize + 2.0, accuracy: 0.001)
        XCTAssertEqual(columnWidthsSnapshot(), "80,80,80,80")
        XCTAssertEqual(relativeSizesSnapshot(), "2,2,0,0")

        // Leading-edge scrolling when Shift+Down extends selection taller than viewport (`desktop-zoom.ts:278-286`)
        var longSheet = Sheet.makeEmpty(cols: 1, rows: 90)
        for i in 0..<90 {
            longSheet.root.modifyCell(at: [i]) { $0.text = "Row \(i)" }
        }
        let longDoc = SheetDocument(doc: longSheet, name: "long.cts")
        longDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        view.applyHostUpdate(document: longDoc, configuration: CanvasHostConfiguration(), delegate: harness.delegate)
        view.controller.stopCameraAnimationImmediately()

        for _ in 0..<60 {
            sendKeyDown(to: view, characters: "", keyCode: 125, modifiers: [.shift])
        }
        view.controller.stopCameraAnimationImmediately()
        let longLayout = view.controller.currentLayout()
        let row60Box = try XCTUnwrap(TreeSheetsLayout.box(for: [60], in: longLayout))
        let row60Screen = view.controller.targetCamera.documentToScreen(row60Box.frame)
        XCTAssertGreaterThanOrEqual(row60Screen.minY, -2.0)
        XCTAssertLessThanOrEqual(row60Screen.maxY, view.bounds.height + 2.0)
    }

    // MARK: - 3. Scattered Multi-Selection, Knob Drag, Recursive Shift Format, Range Fold, Drag Move/Copy & Edge Auto-Scroll (`desktop-selection.ts`)

    func testDesktopSelectionMultiSelectKnobRecursiveFormatGroupFoldDragMoveCopyAndEdgeScroll() throws {
        var gridSheet = Sheet.makeEmpty(cols: 3, rows: 3)
        for i in 0..<9 {
            gridSheet.root.modifyCell(at: [i]) { cell in
                cell.text = "Cell \(i)"
                if i < 2 {
                    var sub = try! Grid(cols: 1, rows: 1)
                    sub.cells[0].text = "Nested \(i)"
                    cell.grid = sub
                }
            }
        }
        gridSheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)

        let doc = SheetDocument(doc: gridSheet, name: "selection.cts")
        let harness = mountOffscreenCanvas(document: doc)
        let view = harness.view
        defer { harness.window.close() }

        func headerDocPoint(_ path: CellPath) throws -> CGPoint {
            let box = try XCTUnwrap(TreeSheetsLayout.box(for: path, in: view.controller.currentLayout()))
            return CGPoint(x: box.x + min(8.0, box.w * 0.5), y: box.y + min(8.0, box.h * 0.5))
        }

        // 1. Scattered Cmd+click adds [2] to multi-selection; clicking [2] again with Cmd removes it; clicking again re-adds it
        sendMouseClick(to: view, atDocumentPoint: try headerDocPoint([2]), modifiers: [.command])
        XCTAssertEqual(doc.extraSelections, [GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)])
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))

        sendMouseClick(to: view, atDocumentPoint: try headerDocPoint([2]), modifiers: [.command])
        XCTAssertTrue(doc.extraSelections.isEmpty)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        sendMouseClick(to: view, atDocumentPoint: try headerDocPoint([2]), modifiers: [.command])
        XCTAssertEqual(doc.extraSelections.count, 1)

        // 2. BOLD formats scattered selection while preserving extraSelections; Shift+BOLD recursively formats descendants in 1 undo step
        view.executeEditCommand("BOLD", recursive: false)
        XCTAssertEqual(
            [[0], [1], [2], [0, 0]].map { String(doc.doc.cell(at: $0)?.style ?? 0) }.joined(separator: ","),
            "1,0,1,0"
        )
        XCTAssertEqual(doc.extraSelections.count, 1)

        view.executeEditCommand("BOLD", recursive: true)
        XCTAssertEqual(
            [[0], [0, 0], [2]].map { String(doc.doc.cell(at: $0)?.style ?? 0) }.joined(separator: ","),
            "1,1,1"
        )
        view.executeEditCommand("BOLD", recursive: true)
        XCTAssertEqual(
            [[0], [0, 0], [2]].map { String(doc.doc.cell(at: $0)?.style ?? 0) }.joined(separator: ","),
            "0,0,0"
        )
        sendKeyDown(to: view, characters: "z", keyCode: 6, modifiers: [.command])
        XCTAssertEqual(
            [[0], [0, 0], [2]].map { String(doc.doc.cell(at: $0)?.style ?? 0) }.joined(separator: ","),
            "1,1,1"
        )
        XCTAssertTrue(doc.extraSelections.isEmpty, "Undo must clear extraSelections")

        // 3. Drag bottom-right 6x6 selection knob from [0] to [4] -> 2x2 rectangular selection
        sendMouseClick(to: view, atDocumentPoint: try headerDocPoint([0]))
        let sel0Rect = try XCTUnwrap(
            TreeSheetsLayout.selectionRect(for: doc.doc.selection!, in: view.controller.currentLayout(), sheet: doc.doc)
        )
        let knobPoint = CGPoint(x: sel0Rect.maxX - 1.0, y: sel0Rect.maxY - 1.0)
        sendMouseDrag(to: view, fromDocumentPoint: knobPoint, toDocumentPoint: try headerDocPoint([4]), steps: 6)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))

        // Right-clicking inside child grid [1, 0] preserves the outer 2x2 range selection!
        let child10WinPt = view.windowPoint(forDocumentPoint: try headerDocPoint([1, 0]))
        if let rightEv = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: child10WinPt,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 99,
            clickCount: 1,
            pressure: 1.0
        ) {
            _ = view.menu(for: rightEv)
        }
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))

        // ALIGNRIGHT formats only the 2x2 selected cells (not [1, 0])
        view.executeEditCommand("ALIGNRIGHT", recursive: false)
        XCTAssertEqual(
            [[0], [1], [2], [3], [4], [5], [1, 0]].map { String(doc.doc.cell(at: $0)?.align ?? 0) }.joined(separator: ","),
            "3,3,0,3,3,0,0"
        )

        // Cmd + double-click inside the 2x2 range folds BOTH [0] and [1], and Cmd+Z unfolds both!
        sendMouseClick(to: view, atDocumentPoint: try headerDocPoint([0]), modifiers: [.command], clickCount: 2)
        XCTAssertEqual(doc.doc.cell(at: [0])?.grid?.folded, true)
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.folded, true)
        sendKeyDown(to: view, characters: "z", keyCode: 6, modifiers: [.command])
        XCTAssertEqual(doc.doc.cell(at: [0])?.grid?.folded, false)
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.folded, false)

        // Double-click word selection on "Cell 8" selects "Cell" ([0, 4])
        let cell8Box = try XCTUnwrap(TreeSheetsLayout.box(for: [8], in: view.controller.currentLayout()))
        let cell8Char1 = TreeSheetsLayout.caretRect(in: cell8Box, scalarIndex: 1, options: view.configuration.viewOptions)
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: cell8Char1.minX + 1.0, y: cell8Char1.midY), clickCount: 2)
        XCTAssertEqual(doc.editing?.caret.start, 0)
        XCTAssertEqual(doc.editing?.caret.end, 4)
        sendKeyDown(to: view, characters: "\u{1b}", keyCode: 53)

        // 4. Cmd+drag moves cell + note + subgrid + photo to trailing bottom thin insertion line; Option+drag copies!
        let badgePNG = try makeSolidImageData(width: 16, height: 16, format: .png)
        var transfers = Sheet.makeEmpty(cols: 1, rows: 3)
        let picIdx = TreeSheetsPictures.pictureIndex(in: &transfers, picture: Picture(format: .png, scale: 1.0, bytes: badgePNG))
        transfers.root.modifyCell(at: [0]) { c in
            c.text = "Chapter"
            c.note = "Keep this note"
            var sub = try! Grid(cols: 1, rows: 1)
            sub.cells[0].text = "Illustration"
            sub.cells[0].image = picIdx
            c.grid = sub
        }
        transfers.root.modifyCell(at: [1]) { $0.text = "Middle" }
        transfers.root.modifyCell(at: [2]) { $0.text = "Last" }

        let transferDoc = SheetDocument(doc: transfers, name: "transfers.cts")
        view.applyHostUpdate(document: transferDoc, configuration: CanvasHostConfiguration(), delegate: harness.delegate)
        view.controller.stopCameraAnimationImmediately()

        let transferLayout = view.controller.currentLayout()
        let t0Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: transferLayout))
        let t2Box = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: transferLayout))
        let bottomThinDrop = CGPoint(x: t2Box.x + 8.0, y: t2Box.frame.maxY - 1.0)
        sendMouseDrag(
            to: view,
            fromDocumentPoint: CGPoint(x: t0Box.x + 8.0, y: t0Box.y + 8.0),
            toDocumentPoint: bottomThinDrop,
            steps: 6,
            modifiers: [.command]
        )
        XCTAssertEqual(
            [[0], [1], [2]].compactMap { transferDoc.doc.cell(at: $0)?.text },
            ["Middle", "Last", "Chapter"]
        )
        XCTAssertEqual(transferDoc.doc.cell(at: [2])?.note, "Keep this note")
        XCTAssertEqual(transferDoc.doc.cell(at: [2, 0])?.image, picIdx)

        let afterMoveLayout = view.controller.currentLayout()
        let moved2Box = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: afterMoveLayout))
        let target1Box = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: afterMoveLayout))
        sendMouseDrag(
            to: view,
            fromDocumentPoint: CGPoint(x: moved2Box.x + 8.0, y: moved2Box.y + 8.0),
            toDocumentPoint: CGPoint(x: target1Box.x + 8.0, y: target1Box.y + 8.0),
            steps: 6,
            modifiers: [.option]
        )
        XCTAssertEqual(
            [[0], [1], [2]].compactMap { transferDoc.doc.cell(at: $0)?.text },
            ["Middle", "Chapter", "Chapter"]
        )
        XCTAssertEqual(transferDoc.doc.cell(at: [1])?.note, "Keep this note")
        XCTAssertEqual(transferDoc.doc.cell(at: [1, 0])?.image, picIdx)

        transferDoc.undo()
        XCTAssertEqual(
            [[0], [1], [2]].compactMap { transferDoc.doc.cell(at: $0)?.text },
            ["Middle", "Last", "Chapter"]
        )

        // 5. Continuous edge auto-scroll when dragging near bottom canvas edge while held!
        var longSheet = Sheet.makeEmpty(cols: 1, rows: 120)
        for i in 0..<120 {
            longSheet.root.modifyCell(at: [i]) { $0.text = "Row \(i)" }
        }
        let longDoc = SheetDocument(doc: longSheet, name: "long.cts")
        view.applyHostUpdate(document: longDoc, configuration: CanvasHostConfiguration(), delegate: harness.delegate)
        view.controller.stopCameraAnimationImmediately()

        let longRow0Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: view.controller.currentLayout()))
        let startScreenPt = view.controller.presentedCamera.documentToScreen(
            CGPoint(x: longRow0Box.frame.midX, y: longRow0Box.frame.midY)
        )
        let bottomEdgePt = CGPoint(x: startScreenPt.x, y: view.bounds.height - 2.0)
        let initialPanY = view.controller.targetCamera.panY

        sendMouseDragInView(
            to: view,
            fromViewPoint: startScreenPt,
            toViewPoint: bottomEdgePt,
            steps: 6,
            release: false
        )
        XCTAssertTrue(view.controller.isEdgeAutoScrolling)

        var simTime: CFTimeInterval = 1000.0
        for _ in 0..<30 {
            simTime += 1.0 / 60.0
            view.stepDisplayLink(at: simTime)
        }
        let midPanY = view.controller.targetCamera.panY
        XCTAssertLessThan(midPanY, initialPanY - 90.0, "Edge auto-scroll must scroll down > 90pt")

        for _ in 0..<30 {
            simTime += 1.0 / 60.0
            view.stepDisplayLink(at: simTime)
        }
        let laterPanY = view.controller.targetCamera.panY
        XCTAssertLessThan(laterPanY, midPanY - 75.0, "Holding near edge must continue auto-scrolling smoothly")

        _ = view.controller.handlePointerUp(at: bottomEdgePt)
        XCTAssertFalse(view.controller.isEdgeAutoScrolling)
    }

    // MARK: - 4. Exact 19-Flow Keyboard Navigation, Wrapped Visual Lines, Cell Split & Focus Restoration (`desktop-navigation.ts`)

    func testDesktopNavigationNineteenKeyboardFlowsWrappedVisualLinesSplitCellAndFocusNotification() throws {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 3)
        for i in 0..<9 {
            sheet.root.modifyCell(at: [i]) { $0.text = String(UnicodeScalar(65 + i)!) }
        }
        sheet.root.modifyCell(at: [4]) { c in
            c.text = "Echo 你好 🌿"
            c.note = "Keep this note"
            c.type = 2
        }
        sheet.root.modifyCell(at: [1]) { c in
            var sub = try! Grid(cols: 1, rows: 2)
            sub.cells[1].text = "Nested leaf"
            c.grid = sub
        }
        sheet.selection = GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1)

        var config = CanvasHostConfiguration()
        config.viewOptions.thin = true
        let doc = SheetDocument(doc: sheet, name: "keyboard.cts")
        let harness = mountOffscreenCanvas(document: doc, configuration: config)
        let view = harness.view
        defer { harness.window.close() }

        func boundsString() -> String {
            guard let s = doc.doc.selection else { return "0,0,0,0" }
            return "\(s.x),\(s.y),\(s.w),\(s.h)"
        }
        func caretPair() -> [Int] {
            guard let c = doc.editing?.caret else { return [-1, -1] }
            return [c.start, c.end]
        }

        // 1-2. Cmd+Shift+Right -> 1,1,2,1; Cmd+Shift+Up -> 1,0,2,2
        sendKeyDown(to: view, characters: "", keyCode: 124, modifiers: [.command, .shift])
        XCTAssertEqual(boundsString(), "1,1,2,1")
        sendKeyDown(to: view, characters: "", keyCode: 126, modifiers: [.command, .shift])
        XCTAssertEqual(boundsString(), "1,0,2,2")

        // 3. Thin vertical line Delete + Undo
        doc.choose(doc.doc.selectionFor(path: [7]))
        sendKeyDown(to: view, characters: "", keyCode: 123) // Left onto thin line (1, 2, 0, 1)
        XCTAssertEqual(boundsString(), "1,2,0,1")
        sendKeyDown(to: view, characters: "", keyCode: 117) // Forward Delete
        XCTAssertEqual(boundsString(), "1,2,0,1")
        XCTAssertEqual(doc.doc.cell(at: [4])?.text, "G")
        sendKeyDown(to: view, characters: "z", keyCode: 6, modifiers: [.command])
        XCTAssertEqual(boundsString(), "1,2,0,1")

        // 4. Direct printable character typing on selected cell enters inline editing immediately; Esc reverts cleanly
        doc.choose(doc.doc.selectionFor(path: [0]))
        sendKeyDown(to: view, characters: "Z", keyCode: 6)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.one?.text, "Z")
        sendKeyDown(to: view, characters: "\u{1b}", keyCode: 53)
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "A")

        // F2 enters inline editing at end ([1, 1]), F2 again commits and exits
        sendKeyDown(to: view, characters: "", keyCode: 120)
        XCTAssertEqual(caretPair(), [1, 1])
        sendKeyDown(to: view, characters: "", keyCode: 120)
        XCTAssertNil(doc.editing)

        // 5-14. Exact 'Echo 你好 🌿' word navigation, word backspace, multi-stage undo/redo & Escape sequence!
        doc.choose(doc.doc.selectionFor(path: [4]))
        sendKeyDown(to: view, characters: "\r", keyCode: 36)
        XCTAssertEqual(caretPair(), [0, 10])

        sendKeyDown(to: view, characters: "", keyCode: 115, modifiers: [.command]) // Cmd+Home
        XCTAssertEqual(caretPair(), [0, 0])

        sendKeyDown(to: view, characters: "", keyCode: 124, modifiers: [.command]) // Cmd+Right
        XCTAssertEqual(caretPair(), [4, 4])

        sendKeyDown(to: view, characters: "", keyCode: 124, modifiers: [.command, .shift]) // Cmd+Shift+Right
        XCTAssertEqual(caretPair(), [4, 7])
        XCTAssertEqual(doc.one?.text, "Echo 你好 🌿")

        sendKeyDown(to: view, characters: "", keyCode: 119, modifiers: [.command]) // Cmd+End
        XCTAssertEqual(caretPair(), [10, 10])

        sendKeyDown(to: view, characters: "\u{7f}", keyCode: 51) // Backspace ('🌿')
        sendKeyDown(to: view, characters: "\u{7f}", keyCode: 51, modifiers: [.command]) // Cmd+Backspace (' ')
        XCTAssertEqual(doc.one?.text, "Echo 你好")

        sendKeyDown(to: view, characters: "z", keyCode: 6, modifiers: [.command]) // Undo while editing
        XCTAssertEqual(doc.one?.text, "Echo 你好 ")
        XCTAssertEqual(caretPair(), [8, 8])

        sendKeyDown(to: view, characters: "Z", charactersIgnoringModifiers: "z", keyCode: 6, modifiers: [.command, .shift]) // Redo
        XCTAssertEqual(doc.one?.text, "Echo 你好")

        sendKeyDown(to: view, characters: "\u{1b}", keyCode: 53) // Escape reverts last edit step
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.one?.text, "Echo 你好 ")

        sendKeyDown(to: view, characters: "z", keyCode: 6, modifiers: [.command]) // Undo restores 'Echo 你好 🌿' + editing [10, 10]!
        XCTAssertEqual(doc.one?.text, "Echo 你好 🌿")
        XCTAssertEqual(caretPair(), [10, 10])

        // 15-17. Cmd+End -> Down exits editor onto thin horizontal line (1, 2, 1, 0); Enter + Esc inserts row (rows == 4); Undo restores (1, 2, 1, 0)
        sendKeyDown(to: view, characters: "", keyCode: 119, modifiers: [.command])
        sendKeyDown(to: view, characters: "", keyCode: 125) // Down
        XCTAssertNil(doc.editing)
        XCTAssertEqual(boundsString(), "1,2,1,0")

        // Typing on a thin line inserts a new row and enters inline editing immediately with that character!
        sendKeyDown(to: view, characters: "N", keyCode: 45)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.one?.text, "N")
        XCTAssertEqual(doc.doc.root.grid?.rows, 4)
        doc.finish(cancel: false)
        doc.undo() // undo 'N' text
        doc.undo() // undo row expand
        XCTAssertEqual(boundsString(), "1,2,1,0")

        sendKeyDown(to: view, characters: "\r", keyCode: 36) // Enter on thin line
        sendKeyDown(to: view, characters: "\u{1b}", keyCode: 53) // Esc keeps newly expanded row
        XCTAssertEqual(doc.doc.root.grid?.rows, 4)
        sendKeyDown(to: view, characters: "z", keyCode: 6, modifiers: [.command])
        XCTAssertEqual(boundsString(), "1,2,1,0")

        // 18-19. Click empty canvas area -> selection == nil; Left, Tab, Backspace, 'x' are all clean no-ops!
        let emptyViewPt = CGPoint(x: view.bounds.width - 15.0, y: view.bounds.height - 15.0)
        _ = view.controller.handlePointerDown(at: emptyViewPt, modifiers: [], clickCount: 1, isSpacePressed: false)
        _ = view.controller.handlePointerUp(at: emptyViewPt)
        XCTAssertNil(doc.doc.selection)
        sendKeyDown(to: view, characters: "", keyCode: 123) // Left
        sendKeyDown(to: view, characters: "\t", keyCode: 48) // Tab
        sendKeyDown(to: view, characters: "\u{7f}", keyCode: 51) // Backspace
        sendKeyDown(to: view, characters: "x", keyCode: 7) // 'x'
        XCTAssertNil(doc.doc.selection)
        XCTAssertEqual(boundsString(), "0,0,0,0")

        // Soft-wrapped visual lines: Up/Down (`R032`), Shift+Up/Down (`R033`), Shift+Home/End anchor preservation (`R034`)
        var wrapSheet = Sheet.makeEmpty(cols: 1, rows: 3, defaultWidth: 6)
        wrapSheet.root.modifyCell(at: [0]) { $0.text = "Header" }
        wrapSheet.root.modifyCell(at: [1]) { $0.text = "Alpha Bravo Charlie" }
        wrapSheet.root.modifyCell(at: [2]) { $0.text = "Footer" }
        var wrapConfig = CanvasHostConfiguration()
        wrapConfig.viewOptions.thin = false
        let wrapDoc = SheetDocument(doc: wrapSheet, name: "wrap.cts")
        wrapDoc.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))
        view.applyHostUpdate(document: wrapDoc, configuration: wrapConfig, delegate: harness.delegate)

        let wrapBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: view.controller.currentLayout()))
        XCTAssertGreaterThanOrEqual(wrapBox.lines.count, 3)

        wrapDoc.begin(.offset(2)) // line 0 ("Alpha "), col 2
        sendKeyDown(to: view, characters: "", keyCode: 125, modifiers: [.shift]) // R033: Shift+Down extends to line 1
        XCTAssertEqual(wrapDoc.editing?.caret.start, 2)
        XCTAssertGreaterThan(wrapDoc.editing?.caret.end ?? 0, 6)

        wrapDoc.editing?.caret = Caret(start: 8, end: 8, backward: false) // inside line 1 ("Bravo ")
        sendKeyDown(to: view, characters: "", keyCode: 119, modifiers: [.shift]) // R034: Shift+End selects to end of visual line 1
        let line1End = wrapDoc.editing?.caret.end ?? 0
        XCTAssertEqual(wrapDoc.editing?.caret.start, 8)
        XCTAssertGreaterThan(line1End, 8)
        sendKeyDown(to: view, characters: "", keyCode: 115, modifiers: [.shift]) // R034: Shift+Home preserves anchor 8!
        XCTAssertEqual(wrapDoc.editing?.caret.end, 8)
        XCTAssertLessThan(wrapDoc.editing?.caret.start ?? 8, 8)

        // R032: Up past first visual line exits editor and selects row 0 ("Header")
        wrapDoc.editing?.caret = Caret(start: 2, end: 2, backward: false)
        sendKeyDown(to: view, characters: "", keyCode: 126) // Up
        XCTAssertNil(wrapDoc.editing)
        XCTAssertEqual(wrapDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        // Option+Shift+Enter (`SPLITCELL`) splits title into 2 side-by-side cells while preserving subgrid & photo!
        let photoBytes = try makeSolidImageData(width: 16, height: 16, format: .png)
        let pIdx = TreeSheetsPictures.pictureIndex(in: &wrapDoc.doc, picture: Picture(format: .png, scale: 1.0, bytes: photoBytes))
        wrapDoc.doc.root.modifyCell(at: [2]) { c in
            c.text = "LeftRight"
            c.image = pIdx
            var sub = try! Grid(cols: 1, rows: 1)
            sub.cells[0].text = "PreservedChild"
            c.grid = sub
        }
        wrapDoc.choose(GridSelection(grid: [], x: 0, y: 2, w: 1, h: 1))
        wrapDoc.begin(.offset(4))
        sendKeyDown(to: view, characters: "\r", keyCode: 36, modifiers: [.option, .shift])
        let splitOwner = try XCTUnwrap(wrapDoc.doc.cell(at: [2]))
        let splitOuterGrid = try XCTUnwrap(splitOwner.grid)
        XCTAssertEqual(splitOuterGrid.cols, 2)
        let splitPairGrid = try XCTUnwrap(splitOuterGrid.cells[0].grid)
        XCTAssertEqual(splitPairGrid.cols, 2)
        XCTAssertEqual(splitPairGrid.cells[0].text, "Left")
        XCTAssertEqual(splitPairGrid.cells[0].image, pIdx, "SPLITCELL must preserve parent cell photo on first split cell")
        XCTAssertEqual(splitPairGrid.cells[1].text, "Right")
        XCTAssertEqual(splitOuterGrid.cells[1].grid?.cells[0].text, "PreservedChild", "SPLITCELL must preserve existing subgrid")

        // Programmatic focus restoration notification (`TreeSheetsFocusActiveCanvas`)
        let externalField = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        harness.window.contentView?.addSubview(externalField)
        XCTAssertTrue(harness.window.makeFirstResponder(externalField))
        XCTAssertNotEqual(harness.window.firstResponder as? NSView, view)

        // When `isFocusedPane == false`, notification must NOT steal focus
        var unfocusedConfig = view.configuration
        unfocusedConfig.isFocusedPane = false
        view.configuration = unfocusedConfig
        NotificationCenter.default.post(name: MetalCanvasView.focusActiveCanvasNotification, object: nil)
        XCTAssertNotEqual(harness.window.firstResponder as? NSView, view)

        // When `isFocusedPane == true`, notification immediately restores `view` as `firstResponder`!
        unfocusedConfig.isFocusedPane = true
        view.configuration = unfocusedConfig
        NotificationCenter.default.post(name: MetalCanvasView.focusActiveCanvasNotification, object: nil)
        XCTAssertEqual(harness.window.firstResponder as? NSView, view)
    }

    // MARK: - 5. Stationary 8-Point Photo Resize, View-Level Scales, Resample/Convert & Metal Visual Fidelity (`desktop-images.ts` & `Drawing.tsx`)

    func testDesktopImagesStationaryResizeViewLevelsResampleConvertAndMetalVisualFidelity() throws {
        let png32 = try makeSolidImageData(width: 32, height: 32, format: .png, red: 40, green: 160, blue: 90)
        let jpg17x11 = try makeSolidImageData(width: 17, height: 11, format: .jpeg, red: 210, green: 110, blue: 45)

        var imgSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        let idxPNG = TreeSheetsPictures.pictureIndex(in: &imgSheet, picture: Picture(format: .png, scale: 1.0, bytes: png32))
        let idxJPG = TreeSheetsPictures.pictureIndex(in: &imgSheet, picture: Picture(format: .jpeg, scale: 1.0, bytes: jpg17x11))
        imgSheet.root.modifyCell(at: [0]) { parent in
            parent.text = "分组"
            parent.note = "Keep this note"
            var sub = try! Grid(cols: 3, rows: 1)
            for i in 0..<3 {
                sub.cells[i].text = "\(i)"
                sub.cells[i].image = (i == 2) ? idxJPG : idxPNG
            }
            parent.grid = sub
        }
        imgSheet.root.modifyCell(at: [1]) { $0.image = idxPNG }

        let doc = SheetDocument(doc: imgSheet, name: "原生图片.cts")
        doc.choose(doc.doc.selectionFor(path: [0, 0]))

        let harness = mountOffscreenCanvas(document: doc)
        let view = harness.view
        defer { harness.window.close() }

        func displayedPhotoSize(at path: CellPath) throws -> CGSize {
            let box = try XCTUnwrap(TreeSheetsLayout.box(for: path, in: view.controller.currentLayout()))
            return try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: box)).size
        }

        // 1. Double-clicking directly on an embedded photo must NOT enter inline text editing (keeps 8 resize handles!)
        let box00Initial = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 0], in: view.controller.currentLayout()))
        let pic00Initial = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: box00Initial))
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: pic00Initial.midX, y: pic00Initial.midY), clickCount: 2)
        XCTAssertNil(doc.editing, "Double-clicking a photo without Cmd must keep resize handles rather than opening text editor")

        // 2. Test all 8 stationary resize handles: opposite anchor & sheet camera stay locked, dirty stays false until mouseUp!
        for handle in PictureResizeHandle.allCases {
            let layoutBefore = view.controller.currentLayout()
            let box00 = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 0], in: layoutBefore))
            let neighborBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 1], in: layoutBefore))
            let picBefore = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: box00))
            let camBefore = view.controller.presentedCamera
            let handleDocPt = handle.position(in: picBefore)
            let handleViewPt = camBefore.documentToScreen(handleDocPt)
            let (dx, dy) = handle.axis
            let (fx, fy) = handle.fixedAnchor

            let draggedViewPt = CGPoint(
                x: handleViewPt.x + CGFloat(dx * 16),
                y: handleViewPt.y + CGFloat(dy * 16)
            )
            sendMouseDragInView(to: view, fromViewPoint: handleViewPt, toViewPoint: draggedViewPt, steps: 5, release: false)

            let preview = try XCTUnwrap(view.controller.picturePreview)
            XCTAssertEqual(preview.previewRect.width, 48.0, accuracy: 0.05, "Handle \(handle) must preview 48x48")
            XCTAssertEqual(preview.previewRect.height, 48.0, accuracy: 0.05)
            XCTAssertEqual(
                Double(preview.previewRect.minX) + Double(preview.previewRect.width) * fx,
                Double(picBefore.minX) + Double(picBefore.width) * fx,
                accuracy: 0.05,
                "Opposite X anchor must stay fixed for \(handle)"
            )
            XCTAssertEqual(
                Double(preview.previewRect.minY) + Double(preview.previewRect.height) * fy,
                Double(picBefore.minY) + Double(picBefore.height) * fy,
                accuracy: 0.05,
                "Opposite Y anchor must stay fixed for \(handle)"
            )
            XCTAssertEqual(view.controller.presentedCamera, camBefore, "Camera must remain stationary during photo drag")
            let neighborDuring = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 1], in: view.controller.currentLayout()))
            XCTAssertEqual(neighborDuring.frame, neighborBox.frame, "Neighbor cell must not reflow mid-drag")
            XCTAssertFalse(doc.dirty, "Document must remain clean until pointer release")

            if handle != PictureResizeHandle.allCases.last {
                // Cancel via Escape for first 7 handles, then commit on final handle (`desktop-images.ts:170-185`)
                sendKeyDown(to: view, characters: "\u{1b}", keyCode: 53)
                XCTAssertNil(view.controller.picturePreview)
                XCTAssertFalse(doc.dirty)
            } else {
                _ = view.controller.handlePointerUp(at: draggedViewPt)
            }
        }

        // Verify committed 48x48 resize in root view, 32x32 independent detail scale when zoomed into [0], and CTS round-trip!
        XCTAssertTrue(doc.dirty)
        XCTAssertEqual(try displayedPhotoSize(at: [0, 0]), CGSize(width: 48.0, height: 48.0))
        XCTAssertEqual(try displayedPhotoSize(at: [0, 1]), CGSize(width: 32.0, height: 32.0))

        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [0])
        XCTAssertEqual(try displayedPhotoSize(at: [0, 0]), CGSize(width: 32.0, height: 32.0))
        XCTAssertTrue(doc.zoom(-1))
        XCTAssertEqual(doc.doc.view, [])
        XCTAssertEqual(try displayedPhotoSize(at: [0, 0]), CGSize(width: 48.0, height: 48.0))

        let ctsBytes = try TreeSheetsCTS.writeCTS(doc.doc)
        let roundTripped = try TreeSheetsCTS.readCTS(ctsBytes)
        let savedImgIdx = try XCTUnwrap(roundTripped.cell(at: [0, 0])?.image)
        XCTAssertEqual(roundTripped.images[savedImgIdx].scale, 2.0 / 3.0, accuracy: 1e-6)

        // 3. IMAGESCN reset, IMAGESCF 50% / 150%, IMAGESCW pixel resample (34x22), IMAGESCP 50% (17x11), SAVE_AS_PNG + no-op repeat
        doc.scaleSelectedPicturesInView(percent: nil) // IMAGESCN
        XCTAssertEqual(try displayedPhotoSize(at: [0, 0]), CGSize(width: 32.0, height: 32.0))

        doc.choose(doc.doc.selectionFor(path: [0]))
        doc.scaleSelectedPicturesInView(percent: 50.0) // IMAGESCF 50% recursively under [0]
        XCTAssertEqual(try displayedPhotoSize(at: [0, 2]).width, 8.5, accuracy: 0.01)
        XCTAssertEqual(try displayedPhotoSize(at: [0, 2]).height, 5.5, accuracy: 0.01)
        XCTAssertEqual(try displayedPhotoSize(at: [0, 0]), CGSize(width: 16.0, height: 16.0))
        XCTAssertEqual(try displayedPhotoSize(at: [1]), CGSize(width: 32.0, height: 32.0))

        doc.choose(doc.doc.selectionFor(path: [0, 2]))
        doc.scaleSelectedPicturesInView(percent: 150.0) // IMAGESCF 150%
        XCTAssertEqual(try displayedPhotoSize(at: [0, 2]).width, 12.75, accuracy: 0.01)
        XCTAssertEqual(try displayedPhotoSize(at: [0, 2]).height, 8.25, accuracy: 0.01)

        doc.scaleSelectedPicturesInView(percent: nil) // IMAGESCN -> 17x11
        XCTAssertEqual(try displayedPhotoSize(at: [0, 2]), CGSize(width: 17.0, height: 11.0))

        XCTAssertEqual(try doc.resampleSelectedPictures(targetWidth: 34), 1) // IMAGESCW 34 -> 34x22
        let resampledIdx1 = try XCTUnwrap(doc.doc.cell(at: [0, 2])?.image)
        let dims34 = TreeSheetsPictures.pixels(doc.doc.images[resampledIdx1])
        XCTAssertEqual(dims34.width, 34)
        XCTAssertEqual(dims34.height, 22)

        XCTAssertEqual(try doc.resampleSelectedPictures(percent: 50.0), 1) // IMAGESCP 50% -> 17x11
        let resampledIdx2 = try XCTUnwrap(doc.doc.cell(at: [0, 2])?.image)
        let dims17 = TreeSheetsPictures.pixels(doc.doc.images[resampledIdx2])
        XCTAssertEqual(dims17.width, 17)
        XCTAssertEqual(dims17.height, 11)

        XCTAssertEqual(try doc.convertSelectedPictures(to: .png), 1) // SAVE_AS_PNG
        let pngConvertedIdx = try XCTUnwrap(doc.doc.cell(at: [0, 2])?.image)
        XCTAssertEqual(doc.doc.images[pngConvertedIdx].format, .png)
        let revAfterConvert = doc.revision
        XCTAssertEqual(try doc.convertSelectedPictures(to: .png), 0, "Repeat SAVE_AS_PNG must be a clean no-op")
        XCTAssertEqual(doc.revision, revAfterConvert)

        // 4. Note hover tooltip (`view.toolTip`) on `mouseMoved` / `mouseExited`
        let cell0Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: view.controller.currentLayout()))
        let noteHeaderWinPt = view.windowPoint(forDocumentPoint: CGPoint(x: cell0Box.x + 8.0, y: cell0Box.y + 8.0))
        if let moveEv = NSEvent.mouseEvent(
            with: .mouseMoved,
            location: noteHeaderWinPt,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 50,
            clickCount: 0,
            pressure: 0.0
        ) {
            view.mouseMoved(with: moveEv)
        }
        XCTAssertEqual(view.toolTip, "Keep this note")

        if let exitEv = NSEvent.enterExitEvent(
            with: .mouseExited,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 51,
            trackingNumber: 0,
            userData: nil
        ) {
            view.mouseExited(with: exitEv)
        }
        XCTAssertNil(view.toolTip)

        // 5. Metal GPU visual pixel verification:
        //    - 6x6 black bottom-right selection knob vs dashed extra-selection outline
        //    - draw == 2 rounded-elbow #808080 tree connector lines
        //    - #36729d border + white fill on 8 photo resize handles
        let renderer = try XCTUnwrap(view.renderer)
        var visualSheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 28)
        let visPhotoIdx = TreeSheetsPictures.pictureIndex(
            in: &visualSheet,
            picture: Picture(format: .png, scale: 1.0, bytes: png32)
        )
        visualSheet.root.modifyCell(at: [0]) { c in
            c.text = "PrimaryPhoto"
            c.image = visPhotoIdx
        }
        visualSheet.root.modifyCell(at: [1]) { c in
            c.text = "ExtraDashed"
            c.note = "Corner dog-ear"
        }
        visualSheet.root.modifyCell(at: [2]) { c in
            c.text = "MindMapRoot"
            c.draw = 2
            var tree = try! Grid(cols: 1, rows: 2)
            tree.cells[0].text = "UpperBranch"
            tree.cells[1].text = "LowerBranch"
            c.grid = tree
        }
        visualSheet.root.modifyCell(at: [3]) { c in
            c.text = "BubbleCell"
            c.draw = 1
            c.background = 0xe6f2ff
        }
        visualSheet.selection = GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1) // primary on [3]

        let visOpts = ViewOptions()
        let visLayout = TreeSheetsLayout.layout(sheet: visualSheet, options: visOpts)
        let visScene = CanvasRenderScene(
            sheet: visualSheet,
            layoutRoot: visLayout,
            options: visOpts,
            viewportSize: CGSize(width: 520, height: 340),
            contentsScale: 2.0,
            camera: CanvasCamera(panX: 0, panY: 0, zoom: 1.0),
            extraSelections: [GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1)], // extra on [1]
            hoveredPath: nil,
            inlineEdit: nil
        )
        let visImage = try renderer.renderOffscreen(scene: visScene)
        let visBuf = PixelBuffer(cgImage: visImage)

        // Primary [3] bottom-right 6x6 black selection knob
        let primaryRect = try XCTUnwrap(
            TreeSheetsLayout.selectionRect(for: visualSheet.selection!, in: visLayout, sheet: visualSheet)
        )
        let knobCenterPx = visBuf.pixel(
            x: Int((primaryRect.maxX + 1.0) * 2.0),
            y: Int((primaryRect.maxY + 1.0) * 2.0)
        )
        XCTAssertLessThan(knobCenterPx.r, 25, "Expected solid black 6x6 bottom-right knob pixel on primary selection")
        XCTAssertLessThan(knobCenterPx.g, 25)
        XCTAssertLessThan(knobCenterPx.b, 25)

        // Extra selection [1] dashed outline: top edge has BOTH dark dash pixels AND light gap pixels!
        let extraRect = try XCTUnwrap(
            TreeSheetsLayout.selectionRect(for: visScene.extraSelections[0], in: visLayout, sheet: visualSheet)
        )
        let extraTopStrip = visBuf.pixels(
            inDocRect: CGRect(x: extraRect.minX + 4.0, y: extraRect.minY - 1.5, width: min(32.0, extraRect.width - 8.0), height: 2.0),
            scale: 2.0
        )
        let hasDarkDash = extraTopStrip.contains { Int($0.r) < 50 && Int($0.g) < 50 && Int($0.b) < 50 }
        let hasLightGap = extraTopStrip.contains { Int($0.r) > 180 && Int($0.g) > 180 && Int($0.b) > 180 }
        XCTAssertTrue(hasDarkDash && hasLightGap, "Extra selection outline must render distinct dashed strokes")

        // draw == 2 mind-map connector between [2] header and [2, 1] ("LowerBranch") renders #808080 stroke pixels
        let treeParentBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: visLayout))
        let lowerBranchBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2, 1], in: visLayout))
        let connectorSX = treeParentBox.x + treeParentBox.tw + 6.0
        let connectorDY = lowerBranchBox.y + lowerBranchBox.vshift + floor(lowerBranchBox.th / 2.0) + 2.0
        let connectorProbe = CGRect(
            x: connectorSX,
            y: treeParentBox.y + treeParentBox.vshift + floor(treeParentBox.th / 2.0) + 2.0,
            width: max(4.0, lowerBranchBox.x - connectorSX),
            height: max(4.0, connectorDY - treeParentBox.y)
        )
        let connectorPixels = visBuf.pixels(inDocRect: connectorProbe, scale: 2.0)
        let hasGrayConnector = connectorPixels.contains { px in
            abs(Int(px.r) - 128) <= 35 && abs(Int(px.g) - 128) <= 35 && abs(Int(px.b) - 128) <= 35
        }
        XCTAssertTrue(hasGrayConnector, "draw == 2 parent-to-child tree connector must render #808080 line/elbow pixels")

        // Select photo cell [0] and verify #36729d border + pure white center on all 8 resize handles
        var photoScene = visScene
        photoScene.sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        photoScene.extraSelections = []
        let photoImg = try renderer.renderOffscreen(scene: photoScene)
        let photoBuf = PixelBuffer(cgImage: photoImg)
        let visPhotoBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: visLayout))
        let visPhotoFrame = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: visPhotoBox))
        for handle in PictureResizeHandle.allCases {
            let c = handle.position(in: visPhotoFrame)
            let centerPx = photoBuf.pixel(x: Int(c.x * 2.0), y: Int(c.y * 2.0))
            XCTAssertGreaterThan(centerPx.r, 235)
            XCTAssertGreaterThan(centerPx.g, 235)
            XCTAssertGreaterThan(centerPx.b, 235)
            let ringPixels = photoBuf.pixels(
                inDocRect: CGRect(x: c.x - 3.5, y: c.y - 3.5, width: 7.0, height: 7.0),
                scale: 2.0
            )
            let hasSteelBlueBorder = ringPixels.contains { px in
                Int(px.b) > Int(px.r) + 40 && Int(px.r) < 160
            }
            XCTAssertTrue(hasSteelBlueBorder, "Handle \(handle) must have #36729d steel-blue border pixels")
        }
    }
}
