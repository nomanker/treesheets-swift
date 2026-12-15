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

        // Extra selection [1] (`upstream/src/grid.h:596-618` `DrawSelect(dc, s, false)`):
        // solid 3pt black frame WITHOUT bottom-right corner knob (aligned to original C++ TreeSheets rather than TS fork dashed outline).
        let extraRect = try XCTUnwrap(
            TreeSheetsLayout.selectionRect(for: visScene.extraSelections[0], in: visLayout, sheet: visualSheet)
        )
        let extraTopStrip = visBuf.pixels(
            inDocRect: CGRect(x: extraRect.minX + 4.0, y: extraRect.minY - 1.5, width: min(32.0, extraRect.width - 8.0), height: 2.0),
            scale: 2.0
        )
        XCTAssertFalse(extraTopStrip.isEmpty)
        XCTAssertTrue(
            extraTopStrip.allSatisfy { Int($0.r) < 50 && Int($0.g) < 50 && Int($0.b) < 50 },
            "Extra selection top bar must be solid 3pt black matching upstream/src/grid.h:596-618"
        )
        let extraKnobOutside = visBuf.pixel(
            x: Int((extraRect.maxX + 2.5) * 2.0),
            y: Int((extraRect.maxY + 2.5) * 2.0)
        )
        XCTAssertGreaterThan(extraKnobOutside.r, 120, "Extra selection must NOT draw a black bottom-right corner knob (upstream/src/grid.h:619)")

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

    // MARK: - 6. 1:1 Arrow-Key, Modifier & Auto-FirstResponder Cross-Check Against TreeSheets TS (`tutorial-zh.cts` + 3x3 Subgrid)

    func testArrowKeyAndModifierCrossCheckAgainstTreeSheetsTSAndAutoFirstResponderParity() throws {
        // Part A: Verify `TreeSheetsMetalCanvas` inside SwiftUI `NSHostingView` automatically claims `window.firstResponder`
        // without requiring a mouse click, so arrow keys move selection immediately upon opening the app!
        let hostedDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 3, defaultWidth: 80))
        let hostingWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        hostingWindow.isReleasedWhenClosed = false
        hostingWindow.contentView = NSHostingView(
            rootView: TreeSheetsMetalCanvas(
                document: hostedDoc,
                configuration: CanvasHostConfiguration(isFocusedPane: true)
            )
        )
        defer { hostingWindow.close() }
        hostingWindow.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        hostingWindow.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let autoFocusedCanvas = try XCTUnwrap(
            hostingWindow.firstResponder as? MetalCanvasView,
            "TreeSheetsMetalCanvas must automatically become window.firstResponder on mount without requiring a click"
        )
        XCTAssertEqual(hostedDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        sendKeyDown(to: autoFocusedCanvas, characters: "", keyCode: 125) // Down -> thin line (0, 1, 1, 0)
        XCTAssertEqual(hostedDoc.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        sendKeyDown(to: autoFocusedCanvas, characters: "", keyCode: 125) // Down -> cell (0, 1, 1, 1)
        XCTAssertEqual(hostedDoc.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))

        // Part B: Verify `Option + Arrows` and `PageUp / PageDown` scroll viewport by 240pt (`AUP`/`ADOWN`/`ALEFT`/`ARIGHT`),
        // `Option+Shift+Up/Down` adjusts column width (`INCWIDTH`/`DECWIDTH`), and `Cmd+Option+Up/Down` runs `INCWIDTHNH`/`DECWIDTHNH`.
        var tallSheet = Sheet.makeEmpty(cols: 4, rows: 60, defaultWidth: 120)
        for idx in 0..<tallSheet.root.grid!.cells.count {
            tallSheet.root.grid!.cells[idx].text = "Cell \(idx) content wide enough to scroll"
        }
        tallSheet.root.grid!.cells[0].grid = try Grid(cols: 2, rows: 2, defaultWidth: 80)
        let scrollDoc = SheetDocument(doc: tallSheet)
        var scrollCfg = CanvasHostConfiguration()
        scrollCfg.viewOptions.centered = false
        let scrollHarness = mountOffscreenCanvas(
            document: scrollDoc,
            configuration: scrollCfg,
            size: NSSize(width: 320, height: 240)
        )
        defer { scrollHarness.window.close() }
        let scrollView = scrollHarness.view

        let cam0 = scrollView.controller.targetCamera
        sendKeyDown(to: scrollView, characters: "", keyCode: 125, modifiers: [.option]) // Option+Down -> ADOWN (+240y)
        let camAfterOptDown = scrollView.controller.targetCamera
        XCTAssertEqual(cam0.panY - camAfterOptDown.panY, 240.0, accuracy: 1.0)
        XCTAssertEqual(scrollDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), "Option+Down must scroll without moving cell selection")

        sendKeyDown(to: scrollView, characters: "", keyCode: 126, modifiers: [.option]) // Option+Up -> AUP (-240y)
        XCTAssertEqual(scrollView.controller.targetCamera.panY, cam0.panY, accuracy: 1.0)

        sendKeyDown(to: scrollView, characters: "", keyCode: 124, modifiers: [.option]) // Option+Right -> ARIGHT (+240x)
        let camAfterOptRight = scrollView.controller.targetCamera
        XCTAssertLessThan(camAfterOptRight.panX, cam0.panX - 10.0)
        sendKeyDown(to: scrollView, characters: "", keyCode: 123, modifiers: [.option]) // Option+Left -> ALEFT (-240x)
        XCTAssertEqual(scrollView.controller.targetCamera.panX, cam0.panX, accuracy: 1.0)

        sendKeyDown(to: scrollView, characters: "", keyCode: 121) // PageDown -> ADOWN
        XCTAssertEqual(cam0.panY - scrollView.controller.targetCamera.panY, 240.0, accuracy: 1.0)
        sendKeyDown(to: scrollView, characters: "", keyCode: 116) // PageUp -> AUP
        XCTAssertEqual(scrollView.controller.targetCamera.panY, cam0.panY, accuracy: 1.0)

        let wBefore = scrollDoc.doc.root.grid!.widths[0]
        let childWBefore = scrollDoc.doc.cell(at: [0])!.grid!.widths[0]
        sendKeyDown(to: scrollView, characters: "", keyCode: 126, modifiers: [.option, .shift]) // Option+Shift+Up -> INCWIDTH (recursive)
        let wAfterRec = scrollDoc.doc.root.grid!.widths[0]
        let childWAfterRec = scrollDoc.doc.cell(at: [0])!.grid!.widths[0]
        XCTAssertGreaterThan(wAfterRec, wBefore)
        XCTAssertGreaterThan(childWAfterRec, childWBefore)

        sendKeyDown(to: scrollView, characters: "", keyCode: 126, modifiers: [.command, .option]) // Cmd+Option+Up -> INCWIDTHNH (non-recursive)
        XCTAssertGreaterThan(scrollDoc.doc.root.grid!.widths[0], wAfterRec)
        XCTAssertEqual(scrollDoc.doc.cell(at: [0])!.grid!.widths[0], childWAfterRec)

        // Part C: 100+ Step Real `NSEvent` Cross-Check Against `treesheet` (`src/core/document.ts` + `edit-commands.ts`) via `tsx`!
        var baseSheet = Sheet.makeEmpty(cols: 3, rows: 3, defaultWidth: 16)
        let labels = ["Alpha One", "Beta Two", "Gamma Three", "Delta Four", "Echo 你好 🌿", "Zeta Wrap Line Words", "Eta Seven", "Theta Eight", "Iota Nine"]
        for i in 0..<9 {
            baseSheet.root.grid!.cells[i].text = labels[i]
        }
        var nested = try Grid(cols: 2, rows: 2, defaultWidth: 16)
        nested.cells[0].text = "SubA"
        nested.cells[1].text = "SubB"
        nested.cells[2].text = "SubC"
        nested.cells[3].text = "SubD"
        baseSheet.root.grid!.cells[4].grid = nested
        baseSheet.selection = GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-arrow-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fixtureURL = tempDir.appendingPathComponent("arrow-fixture.cts")
        try TreeSheetsCTS.writeCTS(baseSheet).write(to: fixtureURL)

        let swiftDoc = SheetDocument(doc: try TreeSheetsCTS.readCTS(Data(contentsOf: fixtureURL)))
        var cfg = CanvasHostConfiguration()
        cfg.viewOptions.thin = true
        let harness = mountOffscreenCanvas(document: swiftDoc, configuration: cfg)
        defer { harness.window.close() }
        let view = harness.view

        struct KeyStep {
            let label: String
            let tsCommand: String
            let thin: Bool
            let keyCode: UInt16
            let chars: String
            let unmod: String?
            let mods: NSEvent.ModifierFlags
        }

        func step(
            _ tsCmd: String,
            thin: Bool = true,
            keyCode: UInt16,
            chars: String = "",
            unmod: String? = nil,
            mods: NSEvent.ModifierFlags = []
        ) -> KeyStep {
            KeyStep(label: tsCmd, tsCommand: tsCmd, thin: thin, keyCode: keyCode, chars: chars, unmod: unmod, mods: mods)
        }

        let steps: [KeyStep] = [
            // 1. Plain arrows with `thin = true`: cell -> thin line -> cell -> grid wrap-around!
            step("LEFT", keyCode: 123),
            step("LEFT", keyCode: 123),
            step("LEFT", keyCode: 123),
            step("LEFT", keyCode: 123), // wraps to right column!
            step("RIGHT", keyCode: 124),
            step("RIGHT", keyCode: 124), // wraps back to left column!
            step("UP", keyCode: 126),
            step("UP", keyCode: 126),
            step("UP", keyCode: 126),
            step("UP", keyCode: 126), // wraps to bottom row!
            step("DOWN", keyCode: 125),
            step("DOWN", keyCode: 125), // wraps to top row!
            step("RIGHT", keyCode: 124),
            step("DOWN", keyCode: 125), // slides vertical thin line parallel downward!
            step("RIGHT", keyCode: 124), // steps into center cell (1,1)!

            // 2. Plain arrows with `thin = false`: direct cell-to-cell clamping at boundaries!
            step("LEFT", thin: false, keyCode: 123),
            step("LEFT", thin: false, keyCode: 123),
            step("RIGHT", thin: false, keyCode: 124),
            step("UP", thin: false, keyCode: 126),
            step("UP", thin: false, keyCode: 126),
            step("DOWN", thin: false, keyCode: 125),

            // 3. `⌘ + Arrows` (`MLEFT`, `MRIGHT`, `MUP`, `MDOWN` moving cells & wrapping around grid) + `⌃ + Arrows`!
            step("MLEFT", keyCode: 123, mods: [.command]),
            step("MLEFT", keyCode: 123, mods: [.command]),
            step("MRIGHT", keyCode: 124, mods: [.command]),
            step("MRIGHT", keyCode: 124, mods: [.control]),
            step("MUP", keyCode: 126, mods: [.command]),
            step("MDOWN", keyCode: 125, mods: [.command]),

            // 4. `Shift + Arrows` (`SLEFT`, `SRIGHT`, `SUP`, `SDOWN`) & `⌘ + Shift + Arrows` (`SCLEFT`, `SCRIGHT`, `SCUP`, `SCDOWN`) & `⌘⇧A`/`⌘⇧B`!
            step("SLEFT", keyCode: 123, mods: [.shift]),
            step("SRIGHT", keyCode: 124, mods: [.shift]),
            step("SRIGHT", keyCode: 124, mods: [.shift]), // thin vertical line!
            step("SRIGHT", keyCode: 124, mods: [.shift]), // crosses anchor right!
            step("SUP", keyCode: 126, mods: [.shift]),
            step("SDOWN", keyCode: 125, mods: [.shift]),
            step("HOME", keyCode: 115),
            step("RIGHT", keyCode: 124),
            step("RIGHT", keyCode: 124),
            step("DOWN", keyCode: 125),
            step("DOWN", keyCode: 125), // back at (1,1)
            step("SCRIGHT", keyCode: 124, mods: [.command, .shift]),
            step("SCUP", keyCode: 126, mods: [.command, .shift]),
            step("MLEFT", keyCode: 123, mods: [.command]), // moves 2x2 block left!
            step("MRIGHT", keyCode: 124, mods: [.command]), // moves 2x2 block right!
            step("HOME", keyCode: 115),
            step("RIGHT", keyCode: 124),
            step("RIGHT", keyCode: 124),
            step("SROWS", keyCode: 11, chars: "B", unmod: "b", mods: [.command, .shift]),
            step("HOME", keyCode: 115),
            step("DOWN", keyCode: 125),
            step("DOWN", keyCode: 125),
            step("SCOLS", keyCode: 0, chars: "A", unmod: "a", mods: [.command, .shift]),
            step("SELECTALL", keyCode: 0, chars: "a", unmod: "a", mods: [.command]),
            step("END", keyCode: 119),

            // 5. Subgrid entry (`Shift+Enter` -> `ENTERGRID`) & C++ Escape exit (`CANCELEDIT`, `upstream/src/selection.h:389-396`)!
            //    Note: original C++ `selection.h:314-354` stays on `(0,0)` thin line on parallel boundary arrows instead of exiting to parent.
            step("UP", keyCode: 126),
            step("UP", keyCode: 126),
            step("LEFT", keyCode: 123),
            step("LEFT", keyCode: 123), // at (1,1) which owns `nested` 2x2 subgrid
            step("ENTERGRID", keyCode: 36, chars: "\r", mods: [.shift]),
            step("RIGHT", keyCode: 124),
            step("RIGHT", keyCode: 124),
            step("DOWN", keyCode: 125),
            step("DOWN", keyCode: 125),
            step("MLEFT", keyCode: 123, mods: [.command]),
            step("MRIGHT", keyCode: 124, mods: [.command]),
            step("HOME", keyCode: 115),
            step("CANCELEDIT", keyCode: 53, chars: "\u{1b}"), // Escape exits subgrid to parent cell (1,1)
            step("ENTERGRID", keyCode: 36, chars: "\r", mods: [.shift]),
            step("CANCELEDIT", keyCode: 53, chars: "\u{1b}"), // Escape exits subgrid to parent cell (1,1)

            // 6. Inline editing: `Enter` (`ENTERCELL`), `⌘+Left/Right` word jump, `⌘+Shift+Left/Right` word select,
            //    `Up/Down` wrapped visual lines + outer edge exit, `⌘+Enter` (`PROGRESSCELL`), `⌥+Enter` (`ENTERCELL_JUMPTOSTART`), `F2`, `Tab`/`Shift+Tab`!
            step("ENTERCELL", keyCode: 36, chars: "\r"), // selects all [0, 10] of "Echo 你好 🌿"
            step("LEFT", keyCode: 123), // collapses to [0, 0]
            step("MRIGHT", keyCode: 124, mods: [.command]), // word right -> [4, 4]
            step("SCRIGHT", keyCode: 124, mods: [.command, .shift]), // word select right -> [4, 7]
            step("SCLEFT", keyCode: 123, mods: [.command, .shift]), // back to [4, 4]
            step("RIGHT", keyCode: 124),
            step("ENTERCELL", keyCode: 36, chars: "\r"), // commits & advances DOWN onto thin line (1,2,1,0)!
            step("ENTERCELL_JUMPTOSTART", keyCode: 36, chars: "\r", mods: [.option]), // inserts new row AND jumps to x=0!
            step("PROGRESSCELL", keyCode: 36, chars: "\r", mods: [.command]), // commits & advances RIGHT onto thin line!
            step("RIGHT", keyCode: 124),
            step("NEXT", keyCode: 48, chars: "\t"), // Tab enters edit mode on next cell
            step("PREV", keyCode: 48, chars: "\t", mods: [.shift]), // Shift+Tab enters edit mode on previous cell
            step("CANCELEDIT", keyCode: 53, chars: "\u{1b}"), // Escape exits inline editing

            // 7. Multi-line wrapped cell ("Zeta Wrap Line Words" at (2,1) with width 16 -> 2 lines): `F2`, `UP`, `MUP`, `DOWN`!
            step("HOME", keyCode: 115),
            step("DOWN", keyCode: 125),
            step("DOWN", keyCode: 125),
            step("RIGHT", keyCode: 124),
            step("RIGHT", keyCode: 124),
            step("RIGHT", keyCode: 124),
            step("RIGHT", keyCode: 124), // cell (2, 1) "Zeta Wrap Line Words"
            step("ENTERCELL_JUMPTOEND", keyCode: 120), // F2 jumps to end of line 2
            step("MUP", keyCode: 126, mods: [.command]), // Cmd+Up moves up 1 visual line inside cell!
            step("UP", keyCode: 126), // Up on line 0 exits cell onto top thin line!
            step("DOWN", keyCode: 125), // back into cell (2, 1)
            step("FOLD", keyCode: 109) // F10
        ]

        var swiftSnapshots: [String] = []
        for s in steps {
            if view.configuration.viewOptions.thin != s.thin {
                var nextCfg = view.configuration
                nextCfg.viewOptions.thin = s.thin
                view.configuration = nextCfg
            }
            sendKeyDown(
                to: view,
                characters: s.chars,
                charactersIgnoringModifiers: s.unmod,
                keyCode: s.keyCode,
                modifiers: s.mods
            )
            let selStr: String
            if let sel = swiftDoc.doc.selection {
                selStr = "\(sel.grid):\(sel.x),\(sel.y),\(sel.w),\(sel.h)"
            } else {
                selStr = "null"
            }
            let editStr: String
            if let ed = swiftDoc.editing {
                editStr = "\(ed.caret.start)-\(ed.caret.end):\(ed.caret.backward)"
            } else {
                editStr = "none"
            }
            let rootTexts = (swiftDoc.doc.root.grid?.cells.map(\.text) ?? []).joined(separator: "|")
            swiftSnapshots.append("\(s.label) => sel=\(selStr) view=\(swiftDoc.doc.view) edit=\(editStr) root=[\(rootTexts)]")
        }

        // Cross-check the exact same sequence against `treesheet` via `npx tsx` if available in workspace
        let tsRepoDir = URL(fileURLWithPath: "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet")
        let tsxBinary = tsRepoDir.appendingPathComponent("node_modules/.bin/tsx")
        guard FileManager.default.isExecutableFile(atPath: tsxBinary.path) else {
            return
        }

        struct TSCommandInput: Codable {
            let label: String
            let cmd: String
            let thin: Bool
        }
        let tsInputs = steps.map { TSCommandInput(label: $0.label, cmd: $0.tsCommand, thin: $0.thin) }
        let stepsJSONURL = tempDir.appendingPathComponent("steps.json")
        try JSONEncoder().encode(tsInputs).write(to: stepsJSONURL)

        let scriptURL = tempDir.appendingPathComponent("crosscheck.ts")
        let tsScript = """
        import fs from "node:fs";
        import { readCTS } from "\(tsRepoDir.path)/src/core/cts.ts";
        import { Document } from "\(tsRepoDir.path)/src/core/document.ts";
        import { editCommand } from "\(tsRepoDir.path)/src/core/edit-commands.ts";

        const sheet = readCTS(new Uint8Array(fs.readFileSync(\(String(reflecting: fixtureURL.path)))));
        const d = new Document(sheet);
        const steps = JSON.parse(fs.readFileSync(\(String(reflecting: stepsJSONURL.path)), "utf8"));
        const vars = new Map();
        const out: string[] = [];
        for (const s of steps) {
          editCommand(s.cmd, d, { thin: s.thin, width: 16, variables: vars, message() {} });
          const sel = d.doc.selection
            ? `[${d.doc.selection.grid.join(", ")}]:${d.doc.selection.x},${d.doc.selection.y},${d.doc.selection.w},${d.doc.selection.h}`
            : "null";
          const view = `[${d.doc.view.join(", ")}]`;
          const edit = d.editing ? `${d.editing.start}-${d.editing.end}:${!!d.editing.backward}` : "none";
          const root = d.doc.root.grid!.cells.map(c => c.text).join("|");
          out.push(`${s.label} => sel=${sel} view=${view} edit=${edit} root=[${root}]`);
        }
        process.stdout.write(JSON.stringify(out));
        """
        try tsScript.write(to: scriptURL, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = tsxBinary
        proc.currentDirectoryURL = tsRepoDir
        proc.arguments = [scriptURL.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        let errOutput = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(proc.terminationStatus, 0, "tsx cross-check failed: \(errOutput)")
        let tsSnapshots = try JSONDecoder().decode([String].self, from: outPipe.fileHandleForReading.readDataToEndOfFile())

        XCTAssertEqual(swiftSnapshots.count, tsSnapshots.count)
        for i in 0..<min(swiftSnapshots.count, tsSnapshots.count) {
            XCTAssertEqual(
                swiftSnapshots[i],
                tsSnapshots[i],
                "Step #\(i) (\(steps[i].label)) diverged between Swift MetalCanvasView and TreeSheets TS!"
            )
        }
    }

    // MARK: - Wave 10: Quick Tag Popup Menu (`⌘ + Right-Click` / `⌘ + Control + Click`), Delegate Context Menu & Undo Parity

    func testQuickTagPopupMenuAndMacOSSecondaryClickGestures() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.modifyCell(at: [0]) { $0.text = "Task A" }
        sheet.root.modifyCell(at: [1]) { $0.text = "Urgent" }
        sheet.root.modifyCell(at: [2]) { $0.text = "Task C" }
        sheet.root.modifyCell(at: [3]) { $0.text = "NewTag"; $0.background = 0xffe0c0; $0.color = 0x800000 }

        let doc = SheetDocument(doc: sheet, name: "Wave10Tags.cts")
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        let harness = mountOffscreenCanvas(document: doc)
        let view = harness.view
        defer { harness.window.close() }

        func makeMenuEvent(
            type: NSEvent.EventType,
            atCell path: CellPath,
            modifiers: NSEvent.ModifierFlags
        ) throws -> NSEvent {
            let box = try XCTUnwrap(TreeSheetsLayout.box(for: path, in: view.controller.currentLayout()))
            let winPt = view.windowPoint(forDocumentPoint: CGPoint(x: box.frame.midX, y: box.frame.midY))
            return try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: type,
                    location: winPt,
                    modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: harness.window.windowNumber,
                    context: nil,
                    eventNumber: 7,
                    clickCount: 1,
                    pressure: 1.0
                )
            )
        }

        // 1. When `doc.tags` is empty, `⌘ + Right-Click` omits the leading separator (`[TAGADD, TAGREMOVE]`)
        let emptyTagPopupEv = try makeMenuEvent(type: .rightMouseDown, atCell: [3], modifiers: [.command])
        XCTAssertTrue(MetalCanvasView.isQuickTagPopupEvent(emptyTagPopupEv))
        let emptyTagMenu = try XCTUnwrap(view.menu(for: emptyTagPopupEv))
        XCTAssertEqual(doc.onePath, [3], "Right-click outside prior selection must select the clicked cell")
        XCTAssertEqual(emptyTagMenu.items.count, 2)
        XCTAssertFalse(emptyTagMenu.items[0].isSeparatorItem)
        XCTAssertEqual(emptyTagMenu.items[0].title, "Add Cell Text as Tag")
        XCTAssertEqual(emptyTagMenu.items[0].representedObject as? String, "TAGADD")
        XCTAssertEqual(emptyTagMenu.items[1].title, "Remove Cell Text from Tags")
        XCTAssertEqual(emptyTagMenu.items[1].representedObject as? String, "TAGREMOVE")

        // Invoke `TAGADD` directly from the Quick Tag Popup Menu to register `"NewTag"`, plus `"Urgent"` & `"Done"`
        let addTagItem = emptyTagMenu.items[0]
        _ = (addTagItem.target as AnyObject?)?.perform(addTagItem.action, with: addTagItem)
        XCTAssertEqual(doc.doc.tags.map(\.name), ["NewTag"])
        doc.doc.setTag("Urgent", background: 0xffd0d0, foreground: 0x900000)
        doc.doc.setTag("Done", background: 0xd0ffd0, foreground: 0x006000)

        // 2. macOS gesture disambiguation:
        //    - Plain `Right-Click` (`.rightMouseDown`, `[]`) -> NOT tag popup (regular context menu)
        //    - Standard macOS trackpad/mouse `Control + Left-Click` (`.leftMouseDown`, `[.control]`) -> NOT tag popup!
        //    - `⌘ + Right-Click` (`.rightMouseDown`, `[.command]`) -> Quick Tag Popup Menu!
        //    - `⌘ + Control + Left-Click` (`.leftMouseDown`, `[.command, .control]`) -> Quick Tag Popup Menu!
        //    - Physical `⌃ + Right-Click` (`.rightMouseDown`, `[.control]`) -> Quick Tag Popup Menu!
        let plainRightEv = try makeMenuEvent(type: .rightMouseDown, atCell: [1], modifiers: [])
        let ctrlLeftEv = try makeMenuEvent(type: .leftMouseDown, atCell: [1], modifiers: [.control])
        let cmdRightEv = try makeMenuEvent(type: .rightMouseDown, atCell: [1], modifiers: [.command])
        let cmdCtrlLeftEv = try makeMenuEvent(type: .leftMouseDown, atCell: [1], modifiers: [.command, .control])
        let ctrlRightEv = try makeMenuEvent(type: .rightMouseDown, atCell: [1], modifiers: [.control])

        XCTAssertFalse(MetalCanvasView.isQuickTagPopupEvent(plainRightEv))
        XCTAssertFalse(MetalCanvasView.isQuickTagPopupEvent(ctrlLeftEv), "Standard macOS Control+LeftClick must open regular context menu, not tag popup")
        XCTAssertTrue(MetalCanvasView.isQuickTagPopupEvent(cmdRightEv))
        XCTAssertTrue(MetalCanvasView.isQuickTagPopupEvent(cmdCtrlLeftEv))
        XCTAssertTrue(MetalCanvasView.isQuickTagPopupEvent(ctrlRightEv))

        let ctrlLeftMenu = try XCTUnwrap(view.menu(for: ctrlLeftEv))
        XCTAssertNotNil(ctrlLeftMenu.items.first(where: { $0.title == "Cut" }))
        XCTAssertNotNil(ctrlLeftMenu.items.first(where: { $0.title == "Bold" }))

        // 3. `⌘ + Right-Click` on cell `[1]` ("Urgent") lists `[tag:NewTag, tag:Urgent (.on), tag:Done, separator, TAGADD, TAGREMOVE]`
        let populatedTagMenu = try XCTUnwrap(view.menu(for: cmdRightEv))
        XCTAssertEqual(populatedTagMenu.items.count, 6)
        XCTAssertEqual(populatedTagMenu.items[0].representedObject as? String, "tag:NewTag")
        XCTAssertEqual(populatedTagMenu.items[0].state, .off)
        XCTAssertEqual(populatedTagMenu.items[1].representedObject as? String, "tag:Urgent")
        XCTAssertEqual(populatedTagMenu.items[1].state, .on)
        XCTAssertEqual(populatedTagMenu.items[2].representedObject as? String, "tag:Done")
        XCTAssertEqual(populatedTagMenu.items[2].state, .off)
        XCTAssertTrue(populatedTagMenu.items[3].isSeparatorItem)
        XCTAssertEqual(populatedTagMenu.items[4].representedObject as? String, "TAGADD")
        XCTAssertEqual(populatedTagMenu.items[5].representedObject as? String, "TAGREMOVE")

        // 4. Multi-select cell `[0]` ("Task A") + cell `[2]` ("Task C") via `⌘`-selection, `⌘ + Control + Click` on `[0]`
        //    (must preserve multi-selection!), click `"tag:Done"`, and verify Undo / Redo!
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.toggleSelection(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))
        XCTAssertEqual(doc.extraSelections.count, 1)

        let multiTagEv = try makeMenuEvent(type: .leftMouseDown, atCell: [0], modifiers: [.command, .control])
        let multiTagMenu = try XCTUnwrap(view.menu(for: multiTagEv))
        XCTAssertEqual(doc.extraSelections.count, 1, "Right-clicking on an extra-selected cell must preserve multi-selection")
        let doneTagItem = try XCTUnwrap(multiTagMenu.items.first(where: { ($0.representedObject as? String) == "tag:Done" }))
        _ = (doneTagItem.target as AnyObject?)?.perform(doneTagItem.action, with: doneTagItem)

        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "Done")
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "Done")

        doc.undo()
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "Task A")
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "Task C")

        doc.redo()
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "Done")
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "Done")

        // 5. Verify `MetalCanvasDelegate.canvasContextMenu(for:tagPopup:)` hook receives exact `tagPopup` flag
        var recordedTagPopupFlags: [Bool] = []
        harness.delegate.onContextMenu = { _, isTagPopup in
            recordedTagPopupFlags.append(isTagPopup)
            let custom = NSMenu(title: isTagPopup ? "CustomQuickTags" : "CustomLocalizedEdit")
            custom.addItem(NSMenuItem(title: isTagPopup ? "QuickTagMarker" : "LocalizedEditMarker", action: nil, keyEquivalent: ""))
            return custom
        }
        let customEdit = try XCTUnwrap(view.menu(for: ctrlLeftEv))
        let customTags = try XCTUnwrap(view.menu(for: cmdRightEv))
        XCTAssertEqual(recordedTagPopupFlags, [false, true])
        XCTAssertEqual(customEdit.title, "CustomLocalizedEdit")
        XCTAssertEqual(customTags.title, "CustomQuickTags")
    }

    // MARK: - Wave 10: Double-Click Word-Snap Drag, Triple-Click Full-Cell Select & Margin-Click Focus Preservation

    func testDoubleClickWordSnapDragTripleClickSelectAllAndMarginClickFocus() throws {
        var sheet = Sheet.makeEmpty(cols: 1, rows: 2)
        sheet.root.modifyCell(at: [0]) { $0.text = "Alpha Bravo Charlie Delta" }
        sheet.root.modifyCell(at: [1]) { $0.text = "First line\nSecond line" }

        let doc = SheetDocument(doc: sheet, name: "Wave10MouseUX.cts")
        let harness = mountOffscreenCanvas(document: doc, size: NSSize(width: 960, height: 640))
        let view = harness.view
        defer { harness.window.close() }

        let layout = view.controller.currentLayout()
        let box0 = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: layout))
        let box1 = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: layout))

        func docPointForScalar(_ scalarIdx: Int, in box: LayoutBox) -> CGPoint {
            let caret = TreeSheetsLayout.caretRect(in: box, scalarIndex: scalarIdx, options: view.configuration.viewOptions)
            return CGPoint(x: caret.minX + 2.0, y: caret.midY)
        }

        // 1. Double-click on `"Bravo"` (`[6..<11]`) and drag without releasing:
        //    - Initially selects `"Bravo"` (`start == 6, end == 11`).
        //    - Dragging right onto `'h'` of `"Charlie"` (`scalarIdx == 13`) snaps selection end to full `"Charlie"` (`6..<19`)!
        //    - Dragging left onto `'l'` of `"Alpha"` (`scalarIdx == 1`) snaps selection start to `0` while keeping `"Bravo"` (`0..<11`, `backward == true`)!
        let bravoPt = docPointForScalar(7, in: box0)   // 'r' in "Bravo"
        let charliePt = docPointForScalar(13, in: box0) // 'h' in "Charlie"
        let alphaPt = docPointForScalar(1, in: box0)    // 'l' in "Alpha"

        let winNum = harness.window.windowNumber
        let ts = ProcessInfo.processInfo.systemUptime
        let bravoWin = view.windowPoint(forDocumentPoint: bravoPt)
        let charlieWin = view.windowPoint(forDocumentPoint: charliePt)
        let alphaWin = view.windowPoint(forDocumentPoint: alphaPt)

        view.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: bravoWin, modifierFlags: [], timestamp: ts,
            windowNumber: winNum, context: nil, eventNumber: 30, clickCount: 2, pressure: 1.0
        )))
        XCTAssertEqual(doc.editing?.caret.start, 6)
        XCTAssertEqual(doc.editing?.caret.end, 11)
        XCTAssertEqual(view.accessibilitySelectedText(), "Bravo")

        view.mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: charlieWin, modifierFlags: [], timestamp: ts + 0.02,
            windowNumber: winNum, context: nil, eventNumber: 30, clickCount: 2, pressure: 1.0
        )))
        XCTAssertEqual(doc.editing?.caret.start, 6)
        XCTAssertEqual(doc.editing?.caret.end, 19, "Drag-after-double-click must snap to full word 'Charlie'")
        XCTAssertEqual(doc.editing?.caret.backward, false)
        XCTAssertEqual(view.accessibilitySelectedText(), "Bravo Charlie")

        view.mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: alphaWin, modifierFlags: [], timestamp: ts + 0.04,
            windowNumber: winNum, context: nil, eventNumber: 30, clickCount: 2, pressure: 1.0
        )))
        XCTAssertEqual(doc.editing?.caret.start, 0, "Backward drag-after-double-click must snap to start of 'Alpha'")
        XCTAssertEqual(doc.editing?.caret.end, 11, "Backward drag-after-double-click must retain anchor word 'Bravo'")
        XCTAssertEqual(doc.editing?.caret.backward, true)
        XCTAssertEqual(view.accessibilitySelectedText(), "Alpha Bravo")

        view.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: alphaWin, modifierFlags: [], timestamp: ts + 0.06,
            windowNumber: winNum, context: nil, eventNumber: 30, clickCount: 2, pressure: 0.0
        )))
        XCTAssertEqual(view.accessibilitySelectedText(), "Alpha Bravo")

        // 2. Triple-click (`clickCount == 3`) on multiline cell `[1]` ("First line\nSecond line") selects ALL text in the cell
        let line1Pt = docPointForScalar(2, in: box1)
        sendMouseClick(to: view, atDocumentPoint: line1Pt, clickCount: 1)
        sendMouseClick(to: view, atDocumentPoint: line1Pt, clickCount: 2)
        XCTAssertEqual(view.accessibilitySelectedText(), "First")

        sendMouseClick(to: view, atDocumentPoint: line1Pt, clickCount: 3)
        let fullText1 = "First line\nSecond line"
        XCTAssertEqual(doc.editing?.caret.start, 0)
        XCTAssertEqual(doc.editing?.caret.end, fullText1.utf16.count)
        XCTAssertEqual(view.accessibilitySelectedText(), fullText1)

        // 3. Double-clicking / triple-clicking inside an ALREADY-dirty inline edit session preserves `editing.changed`
        //    so `Escape` still reverts the session's edits cleanly (`R001` parity)!
        doc.typeText("Edited words here")
        XCTAssertEqual(doc.one?.text, "Edited words here")
        XCTAssertEqual(doc.editing?.changed, true)
        let editedBox1 = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: view.controller.currentLayout()))
        let wordsPt = docPointForScalar(8, in: editedBox1) // inside "words"
        sendMouseClick(to: view, atDocumentPoint: wordsPt, clickCount: 2)
        XCTAssertEqual(view.accessibilitySelectedText(), "words")
        XCTAssertEqual(doc.editing?.changed, true, "Double-click inside active edit session must preserve editing.changed")
        view.handleEscapeCommand()
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: [1])?.text, fullText1, "Escape after double-click inside dirty session must revert to original text")

        // 4. Clicking on empty canvas margin outside the sheet clears selection & inline editing (`d.choose(null)`)
        //    while keeping `MetalCanvasView` as `window.firstResponder` (even if an auxiliary `NSTextField` held focus!)
        let container = NSView(frame: harness.window.contentView!.bounds)
        let auxTextField = NSTextField(frame: NSRect(x: 0, y: 610, width: 200, height: 24))
        view.frame = NSRect(x: 0, y: 0, width: 960, height: 600)
        container.addSubview(view)
        container.addSubview(auxTextField)
        harness.window.contentView = container
        harness.window.layoutIfNeeded()
        view.controller.stopCameraAnimationImmediately()

        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.begin(.end)
        XCTAssertNotNil(doc.doc.selection)
        XCTAssertNotNil(doc.editing)

        _ = harness.window.makeFirstResponder(auxTextField)
        XCTAssertTrue(harness.window.firstResponder is NSTextView, "Precondition: field editor should hold firstResponder")

        let marginWinPt = view.windowPoint(fromTopLeftViewPoint: CGPoint(x: 920, y: 560))
        view.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: marginWinPt, modifierFlags: [], timestamp: ts + 0.2,
            windowNumber: winNum, context: nil, eventNumber: 40, clickCount: 1, pressure: 1.0
        )))
        view.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: marginWinPt, modifierFlags: [], timestamp: ts + 0.22,
            windowNumber: winNum, context: nil, eventNumber: 40, clickCount: 1, pressure: 0.0
        )))

        XCTAssertNil(doc.doc.selection, "Clicking empty canvas margin must clear selection to nil")
        XCTAssertNil(doc.editing, "Clicking empty canvas margin must exit inline editing")
        XCTAssertTrue(doc.extraSelections.isEmpty)
        XCTAssertTrue(harness.window.firstResponder === view, "Clicking empty canvas margin must focus and preserve MetalCanvasView as firstResponder")
    }

    // MARK: - 10. Nested Photo+Child Selection, Spacebar Non-Lockup, Parent-Edit Child Click, Window Blur & Up/Down Round-Trip

    func testNestedPhotoCellSelectionSpaceKeyNonLockupInlineChildClickAndArrowRoundTrip() throws {
        // Reconstruct the exact nested `tutorial-zh.cts` hierarchy from live user testing:
        // `[2, 0]` (`基础知识`, 1x8) -> `[2, 0, 1]` ("你好呀...") -> `[2, 0, 1, 0]` ("谢谢你对我的喜欢呀")
        // -> `[2, 0, 1, 0, 0]` (embedded screenshot photo) -> `[2, 0, 1, 0, 0, 0]` (empty 1x1 child cell below photo).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let tutorialCandidates = [
            repoRoot.deletingLastPathComponent().appendingPathComponent("treesheet/upstream/TS/examples/tutorial-zh.cts"),
            repoRoot.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("treesheet/upstream/TS/examples/tutorial-zh.cts"),
            repoRoot.appendingPathComponent("release/TreeSheets.app/Contents/Resources/examples/tutorial-zh.cts")
        ]
        let tutorialPath = try XCTUnwrap(tutorialCandidates.first { FileManager.default.fileExists(atPath: $0.path) })
        let sheetData = try Data(contentsOf: tutorialPath)
        var sheet = try TreeSheetsCTS.readCTS(sheetData)

        let pngBytes = try makeSolidImageData(width: 220, height: 150, format: .png, red: 235, green: 242, blue: 250)
        let imgIdx = TreeSheetsPictures.pictureIndex(in: &sheet, picture: Picture(format: .png, scale: 1.0, bytes: pngBytes))

        var level3 = try Grid(cols: 1, rows: 1)
        level3.cells[0].text = ""
        var level2 = try Grid(cols: 1, rows: 1)
        level2.cells[0].image = imgIdx
        level2.cells[0].grid = level3
        var level1 = try Grid(cols: 1, rows: 1)
        level1.cells[0].text = "谢谢你对我的喜欢呀"
        level1.cells[0].grid = level2

        sheet.root.modifyCell(at: [2, 0, 1]) { cell in
            cell.text = "你好呀，可以看到我的输入吗，我感觉这个很好，我很喜欢这个"
            cell.grid = level1
        }

        let doc = SheetDocument(doc: sheet, name: "tutorial-zh.cts")
        doc.choose(doc.doc.selectionFor(path: [2, 0, 1, 0, 0]))

        let harness = mountOffscreenCanvas(document: doc, size: CGSize(width: 1100, height: 820))
        let view = harness.view
        defer { harness.window.close() }
        view.controller.revealSelection(animated: false)
        view.controller.stopCameraAnimationImmediately()

        let layout = view.controller.currentLayout()
        let photoBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2, 0, 1, 0, 0], in: layout))
        let photoRect = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: photoBox))
        let childBelowBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2, 0, 1, 0, 0, 0], in: layout))
        let parentBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2, 0, 1, 0], in: layout))
        let grandParentBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2, 0, 1], in: layout))
        let step3Box = try XCTUnwrap(TreeSheetsLayout.box(for: [2, 0, 2], in: layout))
        let step9Box = try XCTUnwrap(TreeSheetsLayout.box(for: [2, 1, 0], in: layout))

        // 1. Clicking the center of the selected photo must NOT start a photo resize; selection stays on photo cell.
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: photoRect.midX, y: photoRect.midY))
        XCTAssertEqual(doc.onePath, [2, 0, 1, 0, 0])
        XCTAssertFalse(view.controller.isResizingPhoto)

        // 2. Clicking the empty 1x1 child cell directly below the selected photo must select `[2, 0, 1, 0, 0, 0]`
        //    (must NOT be stolen by the photo's bottom resize handle!), AND `buildRenderScene` must reflect the new
        //    selection IMMEDIATELY on Click #1 even though `document.revision` did not change!
        let layoutCountBeforeClicks = view.controller.layoutComputationCount
        let revisionBeforeClicks = doc.revision
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: childBelowBox.frame.midX, y: childBelowBox.frame.midY))
        XCTAssertEqual(doc.onePath, [2, 0, 1, 0, 0, 0], "Clicking child cell immediately below selected image must select that child cell")
        XCTAssertEqual(doc.revision, revisionBeforeClicks, "Selection click must not mutate document.revision")
        XCTAssertEqual(
            view.controller.buildRenderScene(caretVisible: true).sheet.selection,
            doc.doc.selection,
            "Rendered Metal scene MUST immediately show new selection on Click #1 (never stale cachedDisplaySheet!)"
        )

        // 3. Re-select the photo cell, then click sibling `(3)` and right-column `(9)` — both must switch selection AND rendered scene on Click #1!
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: photoRect.midX, y: photoRect.midY))
        XCTAssertEqual(doc.onePath, [2, 0, 1, 0, 0])
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)

        let beforeClickStep3Image = try view.renderOffscreenImage()
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: step3Box.frame.midX, y: step3Box.frame.midY))
        XCTAssertEqual(doc.onePath, [2, 0, 2], "Clicking step (3) after selecting photo cell must select step (3)")
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        let afterClickStep3Image = try view.renderOffscreenImage()

        // Pixel-verify that the Metal GPU output actually changed on Click #1 (black selection frame moved onto step (3)!)
        let bufBefore = PixelBuffer(cgImage: beforeClickStep3Image)
        let bufAfter = PixelBuffer(cgImage: afterClickStep3Image)
        XCTAssertNotEqual(bufBefore.bytes, bufAfter.bytes, "Single click on step (3) must immediately update rendered Metal frame pixels")

        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: step9Box.frame.midX, y: step9Box.frame.midY))
        XCTAssertEqual(doc.onePath, [2, 1, 0], "Clicking step (9) in right column must select step (9)")
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        XCTAssertEqual(
            view.controller.layoutComputationCount,
            layoutCountBeforeClicks,
            "Pure selection clicks should preserve O(1) layout cache hits while rendering live selection"
        )

        // 4. Spacebar in grid mode must NEVER lock clicks into pan mode even if window resigns key without `keyUp(49)`!
        //    Instead, Spacebar enters inline edit with `" "` (1:1 with `TreeSheets TS` `main.tsx:100`), and clicking another cell works cleanly.
        doc.choose(doc.doc.selectionFor(path: [2, 0, 1, 0, 0]))
        sendKeyDown(to: view, characters: " ", keyCode: 49)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: harness.window)
        // Click step (3) without ever sending keyUp(49)
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: step3Box.frame.midX, y: step3Box.frame.midY))
        XCTAssertEqual(doc.onePath, [2, 0, 2], "Spacebar + window blur must NEVER lock mouse clicks into pan mode")
        XCTAssertNil(doc.editing)
        // Undo the Spacebar edit so tutorial hierarchy stays clean
        doc.undo()

        // 5. While inline-editing parent cell `[2, 0, 1]` ("你好呀..."), clicking child cell `[2, 0, 1, 0]` ("谢谢你...")
        //    or `[2, 0, 1, 0, 0]` (photo) MUST exit inline editing and select the clicked child cell!
        doc.choose(doc.doc.selectionFor(path: [2, 0, 1]))
        doc.begin(.end)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.onePath, [2, 0, 1])

        let parentHeaderPt = CGPoint(x: parentBox.x + 24.0, y: parentBox.y + 8.0)
        sendMouseClick(to: view, atDocumentPoint: parentHeaderPt)
        XCTAssertNil(doc.editing, "Clicking child cell inside an inline-edited parent must exit parent editing")
        XCTAssertEqual(doc.onePath, [2, 0, 1, 0], "Clicking child cell inside an inline-edited parent must select the child cell")

        // Inline-edit `[2, 0, 1, 0]` and click its photo child `[2, 0, 1, 0, 0]`
        doc.begin(.end)
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: photoRect.midX, y: photoRect.midY))
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.onePath, [2, 0, 1, 0, 0], "Clicking nested photo child while editing parent must select the photo child")

        // 6. Missed `mouseUp` during active photo resize + window blur (`didResignKeyNotification`) must cleanly reset drag state!
        let handleViewPt = view.controller.presentedCamera.documentToScreen(
            CGPoint(x: photoRect.maxX - 2.0, y: photoRect.maxY - 2.0)
        )
        let handleOutcome = view.controller.handlePointerDown(at: handleViewPt, modifiers: [], clickCount: 1)
        XCTAssertEqual(handleOutcome, .startedPhotoResize)
        XCTAssertTrue(view.controller.isResizingPhoto)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: harness.window)
        XCTAssertFalse(view.controller.isResizingPhoto, "Window resignKey must cancel dangling photo resize")
        XCTAssertNil(view.controller.picturePreview)

        // Clicking another cell after cancelled photo resize must immediately select it!
        sendMouseClick(to: view, atDocumentPoint: CGPoint(x: grandParentBox.x + 20.0, y: grandParentBox.y + 8.0))
        XCTAssertEqual(doc.onePath, [2, 0, 1])

        // 7. Full Up -> Down round-trip parity in `[2, 0]` (1x8 grid) with real macOS arrow NSEvents (`[.numericPad, .function]`),
        //    asserting BOTH model selection AND `buildRenderScene().sheet.selection` update on every single Up/Down keypress!
        doc.choose(GridSelection(grid: [2, 0], x: 0, y: 2, w: 1, h: 1)) // step (3)
        let arrowMods: NSEvent.ModifierFlags = [.numericPad, .function]
        sendKeyDown(to: view, characters: "\u{F700}", keyCode: 126, modifiers: arrowMods) // Up -> thin line above row 2
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 2, w: 1, h: 0))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        sendKeyDown(to: view, characters: "\u{F700}", keyCode: 126, modifiers: arrowMods) // Up -> row 1
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 1, w: 1, h: 1))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        sendKeyDown(to: view, characters: "\u{F700}", keyCode: 126, modifiers: arrowMods) // Up -> thin line above row 1
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 1, w: 1, h: 0))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        sendKeyDown(to: view, characters: "\u{F700}", keyCode: 126, modifiers: arrowMods) // Up -> row 0 (step 2)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)

        // Now move straight back Down all the way to row 2 (step 3) and row 3 (step 4)!
        sendKeyDown(to: view, characters: "\u{F701}", keyCode: 125, modifiers: arrowMods) // Down -> thin line below row 0
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 1, w: 1, h: 0))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        sendKeyDown(to: view, characters: "\u{F701}", keyCode: 125, modifiers: arrowMods) // Down -> row 1
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 1, w: 1, h: 1))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        sendKeyDown(to: view, characters: "\u{F701}", keyCode: 125, modifiers: arrowMods) // Down -> thin line below row 1
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 2, w: 1, h: 0))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        sendKeyDown(to: view, characters: "\u{F701}", keyCode: 125, modifiers: arrowMods) // Down -> row 2 (step 3)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 2, w: 1, h: 1))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        sendKeyDown(to: view, characters: "\u{F701}", keyCode: 125, modifiers: arrowMods) // Down -> thin line below row 2
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 3, w: 1, h: 0))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
        sendKeyDown(to: view, characters: "\u{F701}", keyCode: 125, modifiers: arrowMods) // Down -> row 3 (step 4)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [2, 0], x: 0, y: 3, w: 1, h: 1))
        XCTAssertEqual(view.controller.buildRenderScene(caretVisible: true).sheet.selection, doc.doc.selection)
    }

    // MARK: - 11. Wave 13: Wrapped CJK Caret Boundaries, `SheetDocument.arrow` Matrix & `PictureResizer` Keyboard Nudge

    func testWave13WrappedCJKCaretArrowParitySheetArrowEdgeCasesAndPictureResizerKeys() throws {
        // --- Part A: `TextNavigation.moveCaret` on wrapped CJK lines with zero space between lines (`lines[i+1].start == lines[i].start + len`) ---
        let cjkText = "一二三四五六七八九"
        let wrapped = TreeSheetsTextNavigation.wrapLines(cjkText, limit: 6)
        XCTAssertEqual(wrapped.count, 3)
        XCTAssertEqual(wrapped[0], WrappedLine(text: "一二三", start: 0))
        XCTAssertEqual(wrapped[1], WrappedLine(text: "四五六", start: 3))
        XCTAssertEqual(wrapped[2], WrappedLine(text: "七八九", start: 6))
        XCTAssertEqual(wrapped[1].start, wrapped[0].start + wrapped[0].text.unicodeScalars.count)
        XCTAssertEqual(wrapped[2].start, wrapped[1].start + wrapped[1].text.unicodeScalars.count)

        // Start at line 1, col 1 ("四|五六" -> offset 4)
        var caret = Caret(start: 4, end: 4, backward: false)
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "UP", width: 6))
        XCTAssertEqual(caret, Caret(start: 1, end: 1, backward: false), "UP from line 1 col 1 moves to line 0 col 1")

        // UP from line 0 must return false (leave inline editing to move grid selection)
        XCTAssertFalse(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "UP", width: 6))

        // DOWN from line 0 col 1 -> line 1 col 1 -> line 2 col 1 -> false
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "DOWN", width: 6))
        XCTAssertEqual(caret, Caret(start: 4, end: 4, backward: false))
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "DOWN", width: 6))
        XCTAssertEqual(caret, Caret(start: 7, end: 7, backward: false))
        XCTAssertFalse(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "DOWN", width: 6))

        // HOME / END on line 1 (caret at 4)
        caret = Caret(start: 4, end: 4, backward: false)
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "HOME", width: 6))
        XCTAssertEqual(caret, Caret(start: 3, end: 3, backward: false), "HOME at line 1 lands on line 1 start (3)")

        // UP from exact boundary offset 3 (start of line 1, no space between lines!) must stay in cell and move to line 0 start (0)
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "UP", width: 6))
        XCTAssertEqual(caret, Caret(start: 0, end: 0, backward: false), "UP from CJK wrap boundary offset 3 must move to line 0 start (0)")

        // END from line 0 start (0) moves to 3; SDOWN from 3 extends selection down to 6; SUP from 4 extends backward to 1
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "END", width: 6))
        XCTAssertEqual(caret, Caret(start: 3, end: 3, backward: false))
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "SDOWN", width: 6))
        XCTAssertEqual(caret, Caret(start: 3, end: 6, backward: false))

        caret = Caret(start: 4, end: 4, backward: false)
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "SUP", width: 6))
        XCTAssertEqual(caret, Caret(start: 1, end: 4, backward: true))
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: cjkText, caret: &caret, command: "SUP", width: 6))
        XCTAssertEqual(caret, Caret(start: 0, end: 4, backward: true), "SUP past first line clamps focus to 0 while keeping anchor 4")

        // Leading-whitespace wrap fallback parity (`text-navigation.ts:44`: `content.trimEnd() || chars[i]`)
        let wsWrapped = TreeSheetsTextNavigation.wrapLines("   abc", limit: 2)
        XCTAssertEqual(wsWrapped.first?.text, " ")

        // --- Part B: `SheetDocument.arrow` parity matrix (1x1 nested subgrid, (0,0) thin parent exit, multi-row wrap, thin==false) ---
        var s = Sheet.makeEmpty(cols: 2, rows: 3, defaultWidth: 80)
        var nested1x1 = try Grid(cols: 1, rows: 1, defaultWidth: 80)
        nested1x1.cells[0].text = "Leaf"
        s.root.modifyCell(at: [0]) { $0.text = "Parent"; $0.grid = nested1x1 }
        let arrowDoc = SheetDocument(doc: s, name: "arrow-matrix.cts")

        // 1. Inside 1x1 nested subgrid `[0]`:
        arrowDoc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        arrowDoc.arrow(dx: 0, dy: 1, shift: false, thin: true)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [0], x: 0, y: 1, w: 1, h: 0))
        arrowDoc.arrow(dx: 0, dy: 1, shift: false, thin: true)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1), "Down from bottom thin line wraps back to (0,0) in 1x1 grid")

        // Original C++ `upstream/src/selection.h:314-354` (`Dir`):
        // Parallel arrow at `(0,0)` thin line boundary stays on `(0,0)` thin line (never exits to parent); Escape (`parent()`) exits to parent!
        arrowDoc.arrow(dx: 0, dy: -1, shift: false, thin: true)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 0))
        arrowDoc.arrow(dx: -1, dy: 0, shift: false, thin: true)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 0), "Left from (0,0) horizontal thin line must stay clamped at boundary (upstream/src/selection.h:314-317)")

        // Left thin line (0,0, w:0, h:1) -> Up stays clamped at boundary; Left wraps perpendicularly!
        arrowDoc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        arrowDoc.arrow(dx: -1, dy: 0, shift: false, thin: true)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [0], x: 0, y: 0, w: 0, h: 1))
        arrowDoc.arrow(dx: 0, dy: -1, shift: false, thin: true)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [0], x: 0, y: 0, w: 0, h: 1), "Up from (0,0) vertical thin line must stay clamped at boundary (upstream/src/selection.h:314-317)")
        arrowDoc.parent()
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), "parent() exits nested subgrid to parent cell")

        // 2. Multi-row (2x3) thin-line wrap at top/bottom & parallel slide
        arrowDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 0)) // top thin line
        arrowDoc.arrow(dx: 1, dy: 0, shift: false, thin: true) // slide parallel to col 1
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 0))
        arrowDoc.arrow(dx: 0, dy: -1, shift: false, thin: true) // wrap perpendicular to bottom row (row 2)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [], x: 1, y: 2, w: 1, h: 1))
        arrowDoc.arrow(dx: 0, dy: 1, shift: false, thin: true) // bottom thin line (y = 3)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [], x: 1, y: 3, w: 1, h: 0))
        arrowDoc.arrow(dx: 0, dy: 1, shift: false, thin: true) // wrap back to row 0
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))

        // 3. `thin == false`: direct cell-to-cell movement clamped at grid edges
        arrowDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        arrowDoc.arrow(dx: -1, dy: 0, shift: false, thin: false)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), "thin==false clamps at left edge")
        arrowDoc.arrow(dx: 1, dy: 0, shift: false, thin: false)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        arrowDoc.arrow(dx: 0, dy: 1, shift: false, thin: false)
        XCTAssertEqual(arrowDoc.doc.selection, GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))

        // --- Part C: `PictureResizer` Keyboard & Accessibility Nudge (`PictureResizer.tsx:131-139` parity) ---
        var photoSheet = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 80)
        let pngData = try makeSolidImageData(width: 120, height: 80, format: .png, red: 90, green: 150, blue: 220)
        let picIdx = TreeSheetsPictures.pictureIndex(in: &photoSheet, picture: Picture(format: .png, scale: 1.0, bytes: pngData))
        var subGrid = try Grid(cols: 1, rows: 1, defaultWidth: 80)
        subGrid.cells[0].image = picIdx
        photoSheet.root.modifyCell(at: [0]) { $0.text = "Album"; $0.grid = subGrid }
        photoSheet.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)

        let photoDoc = SheetDocument(doc: photoSheet, name: "photo-keys.cts")
        let harness = mountOffscreenCanvas(document: photoDoc, size: NSSize(width: 900, height: 600))
        let view = harness.view
        defer { harness.window.close() }

        // Zoom into [0] so detail view has its own per-view scale layer!
        XCTAssertTrue(photoDoc.zoom(1))
        photoDoc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        view.renderNow()

        func shownDetailWidth() -> Int {
            let cell = photoDoc.doc.cell(at: [0, 0])!
            let pic = photoDoc.doc.images[cell.image]
            let (w, _) = TreeSheetsPictures.pixels(pic)
            let sc = TreeSheetsPictures.pictureViewScale(pic, pathDepth: 2, viewDepth: photoDoc.doc.view.count)
            return Int((Double(w) / sc).rounded())
        }

        XCTAssertEqual(shownDetailWidth(), 120)

        // ⌘⌥→ grows by +1px (`PictureResizer.tsx:137`)
        sendKeyDown(to: view, characters: "\u{F703}", keyCode: 124, modifiers: [.command, .option, .numericPad, .function])
        XCTAssertEqual(shownDetailWidth(), 121)

        // ⇧⌘⌥→ grows by +10px
        sendKeyDown(to: view, characters: "\u{F703}", keyCode: 124, modifiers: [.command, .option, .shift, .numericPad, .function])
        XCTAssertEqual(shownDetailWidth(), 131)

        // ⇧⌘⌥← shrinks by -10px
        sendKeyDown(to: view, characters: "\u{F702}", keyCode: 123, modifiers: [.command, .option, .shift, .numericPad, .function])
        XCTAssertEqual(shownDetailWidth(), 121)

        // Accessibility decrement shrinks by -1px back to 120, increment grows to 121
        XCTAssertTrue(view.accessibilityPerformDecrement())
        XCTAssertEqual(shownDetailWidth(), 120)
        XCTAssertTrue(view.accessibilityPerformIncrement())
        XCTAssertEqual(shownDetailWidth(), 121)

        // Zoom back out to overview (`view == []`): overview width MUST remain untouched at 120px!
        XCTAssertTrue(photoDoc.zoom(-1))
        XCTAssertEqual(shownDetailWidth(), 120, "Per-view keyboard picture resize in detail layer must preserve overview scale")
    }

    // MARK: - Wave 14: Original C++ (`upstream/src/*`) Metal Visual, Hover Badge, Tiny Bars, Colored Grid & Cmd+Click Link Parity

    func testWave14UpstreamCppMetalVisualHoverBadgeAndLinkCursorParity() throws {
        // 1. Primary 5x5 selection knob + 1pt gap + editing L-knob (`upstream/src/grid.h:596-625`)
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 40)
        sheet.root.modifyCell(at: [0]) { c in
            c.text = "Primary"
            c.note = "Hover Note"
        }
        sheet.root.modifyCell(at: [1]) { c in
            c.text = "☑ TaskMatch"
        }
        var foldedChild = try Grid(cols: 1, rows: 1, defaultWidth: 40)
        foldedChild.folded = true
        foldedChild.cells[0].text = "Hidden"
        sheet.root.modifyCell(at: [2]) { c in
            c.text = "FoldOwner"
            c.grid = foldedChild
        }
        var coloredSub = try Grid(cols: 2, rows: 2, defaultWidth: 40)
        coloredSub.spacing = 3
        var subLeaf = try Grid(cols: 1, rows: 1, defaultWidth: 40)
        subLeaf.cells[0].text = "Leaf"
        coloredSub.cells[0].text = "SubA"
        coloredSub.cells[0].grid = subLeaf
        coloredSub.cells[1].text = "SubB"
        coloredSub.cells[2].text = "SubC"
        coloredSub.cells[3].text = "SubD"
        sheet.root.modifyCell(at: [3]) { c in
            c.text = "=6*7"
            c.type = 6
            c.background = 0x404040 // non-white parent cell -> white underlay beneath dashed inner grid (`upstream/src/grid.h:312-316`)
            c.grid = coloredSub
        }
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)

        let doc = SheetDocument(doc: sheet, name: "wave14-visual.cts")
        var cfg = CanvasHostConfiguration()
        cfg.viewOptions.baseSize = 12.0
        cfg.viewOptions.centered = false
        cfg.viewOptions.fast = false
        cfg.viewOptions.hoverShadow = true
        cfg.viewOptions.thin = true

        let view = MetalCanvasView(frame: NSRect(x: 0, y: 0, width: 640, height: 420), document: doc, configuration: cfg)
        view.controller.contentsScale = 2.0
        let renderer = try XCTUnwrap(view.renderer)
        let layout = view.controller.currentLayout()

        // 1a. Non-editing primary selection: 5x5 black knob at `(maxX-2, maxY-2)` with 1pt white gap at `(maxX-2.5, maxY+0.5)`!
        let normalImg = try view.renderOffscreenImage()
        let normalBuf = PixelBuffer(cgImage: normalImg)
        let selRect = try XCTUnwrap(TreeSheetsLayout.selectionRect(for: sheet.selection!, in: layout, sheet: sheet))
        let knobPx = normalBuf.pixel(x: Int((selRect.maxX + 1.0) * 2.0), y: Int((selRect.maxY + 1.0) * 2.0))
        XCTAssertLessThan(knobPx.r, 25, "Primary selection corner knob must be solid black (upstream/src/grid.h:619-623)")
        let gapPx = normalBuf.pixel(x: Int((selRect.maxX - 2.5) * 2.0), y: Int((selRect.maxY + 0.5) * 2.0))
        XCTAssertGreaterThan(gapPx.r, 200, "1pt gap between bottom bar and 5x5 knob must remain clear (upstream/src/grid.h:604, 622)")

        // 1b. Editing primary selection: L-shaped knob STILL visible while editing (`upstream/src/grid.h:619-623`)!
        doc.begin(.end)
        let editImg = try view.renderOffscreenImage()
        let editBuf = PixelBuffer(cgImage: editImg)
        let editKnobPx = editBuf.pixel(x: Int((selRect.maxX + 1.0) * 2.0), y: Int((selRect.maxY + 1.0) * 2.0))
        XCTAssertLessThan(editKnobPx.r, 25, "Editing selection must keep corner L-knob (upstream/src/grid.h:619-623)")
        doc.finish()

        // 2. Dashed inner grid lines on colored parent cell `[3]` draw white contrast underlay (`upstream/src/grid.h:312-316`)
        let subBox0 = try XCTUnwrap(TreeSheetsLayout.box(for: [3, 0], in: layout))
        let subBox1 = try XCTUnwrap(TreeSheetsLayout.box(for: [3, 1], in: layout))
        let innerLineX = subBox1.x - 0.5
        let innerLinePixels = normalBuf.pixels(
            inDocRect: CGRect(x: innerLineX - 0.5, y: subBox0.y + 2.0, width: 1.5, height: max(4.0, subBox0.h - 4.0)),
            scale: 2.0
        )
        let hasWhiteUnderlay = innerLinePixels.contains { Int($0.r) > 235 && Int($0.g) > 235 && Int($0.b) > 235 }
        XCTAssertTrue(hasWhiteUnderlay, "Non-white parent cell must render white underlay beneath dashed inner grid lines (upstream/src/grid.h:312-316)")
        let svgColored = TreeSheetsVectorSVGRenderer.renderSVG(sheet: sheet, options: cfg.viewOptions)
        XCTAssertTrue(svgColored.contains("stroke=\"#ffffff\""), "SVG export must also emit white underlay on colored parent dashed grid lines")

        // 3. Hover over thin vertical border between `[0]` and `[1]` sets thin `hoveredSelection` & renders hover shade (`upstream/src/document.h:515-525`)
        let box0 = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: layout))
        let box1 = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: layout))
        let borderDocPt = CGPoint(x: box1.x - 1.0, y: box0.y + box0.h * 0.5)
        let borderViewPt = view.controller.presentedCamera.documentToScreen(borderDocPt)
        XCTAssertTrue(view.controller.updateHover(at: borderViewPt))
        XCTAssertEqual(view.controller.hoveredSelection?.w, 0, "Hovering vertical cell border must track thin GridSelection (upstream/src/document.h:515-525)")

        // 4. Interactive badge hover highlights (fold `+`, checkbox, note triangle) active even with `hoverShadow == false` (`upstream/src/document.h:1746-1752`)
        var noShadowCfg = cfg
        noShadowCfg.viewOptions.hoverShadow = false
        view.configuration = noShadowCfg

        let box2 = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: layout))
        let foldRect = try XCTUnwrap(TreeSheetsLayout.imageOrBadgeFrame(in: box2))
        _ = view.controller.updateHover(at: view.controller.presentedCamera.documentToScreen(CGPoint(x: foldRect.midX, y: foldRect.midY)))
        XCTAssertNotNil(view.controller.hoverFoldIconRect, "Hovering fold badge must populate hoverFoldIconRect")

        let checkDocPt = CGPoint(x: box1.x + 6.0, y: box1.y + box1.vshift + 2.0 + box1.lineH * 0.5)
        _ = view.controller.updateHover(at: view.controller.presentedCamera.documentToScreen(checkDocPt))
        XCTAssertNotNil(view.controller.hoverCheckRect, "Hovering checkbox must populate hoverCheckRect")

        let noteDocPt = CGPoint(x: box0.x + box0.w - 2.0, y: box0.y + 1.5)
        _ = view.controller.updateHover(at: view.controller.presentedCamera.documentToScreen(noteDocPt))
        XCTAssertNotNil(view.controller.hoverNoteRect, "Hovering note triangle must populate hoverNoteRect")
        let noteHoverImg = try view.renderOffscreenImage()
        let noteHoverBuf = PixelBuffer(cgImage: noteHoverImg)
        let notePxX = Int((box0.x + box0.w - 1.0) * 2.0)
        let notePxY = Int((box0.y + 0.5) * 2.0)
        let notePx = noteHoverBuf.pixel(x: notePxX, y: notePxY)
        XCTAssertGreaterThan(Int(notePx.b) - Int(notePx.r), 80, "Hovered note triangle must highlight in blue system accent (upstream/src/document.h:1750-1752)")
        _ = view.controller.clearHover()

        // 5. Search-matched (`0x0000ff` -> bright red `#ff0000`) & filtered (`0xc0c0c0`) checkbox color parity (`upstream/src/text.h:1028-1040`)
        var searchOpts = cfg.viewOptions
        searchOpts.search = "TaskMatch"
        let searchLayout = TreeSheetsLayout.layout(sheet: sheet, options: searchOpts)
        let searchScene = CanvasRenderScene(
            sheet: sheet,
            layoutRoot: searchLayout,
            options: searchOpts,
            viewportSize: CGSize(width: 640, height: 420),
            contentsScale: 2.0
        )
        let searchBuf = PixelBuffer(cgImage: try renderer.renderOffscreen(scene: searchScene))
        let searchBox1 = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: searchLayout))
        let cbPixels = searchBuf.pixels(
            inDocRect: CGRect(x: searchBox1.x, y: searchBox1.y, width: 16.0, height: searchBox1.lineH + 4.0),
            scale: 2.0
        )
        let hasRedCheckbox = cbPixels.contains { Int($0.r) > 200 && Int($0.g) < 40 && Int($0.b) < 40 }
        XCTAssertTrue(hasRedCheckbox, "Search-matched checkbox must render in bright red #ff0000 (upstream/src/text.h:1028-1040)")
        let svgSearch = TreeSheetsVectorSVGRenderer.renderSVG(sheet: sheet, options: searchOpts)
        XCTAssertTrue(svgSearch.contains("fill=\"#ff0000\" stroke=\"#ff0000\""), "SVG checkbox must turn bright red on search match")

        // 6. Tiny micro-bars: search match (`0x0000ff`) > filtered (`0xc0c0c0`) > tag fg > default (`0x808080`) + `!fast` word breaks (`upstream/src/text.h:942-975`)
        var tinySheet = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: 40)
        tinySheet.setTag("TaggedTiny", background: 0xffffff, foreground: 0x00aa22)
        var deepGrid = try Grid(cols: 1, rows: 3, defaultWidth: 40)
        deepGrid.cells[0].text = "TaggedTiny"
        deepGrid.cells[0].size = 8
        deepGrid.cells[1].text = "foo bar"
        deepGrid.cells[1].size = 8
        deepGrid.cells[2].text = "MatchTiny"
        deepGrid.cells[2].size = 8
        var outer = try Grid(cols: 1, rows: 1, defaultWidth: 40)
        outer.cells[0].text = "Outer"
        outer.cells[0].grid = deepGrid
        tinySheet.root.modifyCell(at: [0]) { $0.text = "Top"; $0.grid = outer }
        var tinyOpts = ViewOptions()
        tinyOpts.baseSize = 6.0 // forces deep cells into `tiny == true`
        tinyOpts.shrink = true
        tinyOpts.fast = false
        tinyOpts.search = "MatchTiny"
        let tinyLayout = TreeSheetsLayout.layout(
            sheet: tinySheet,
            options: tinyOpts,
            filter: Set([[0, 0, 0], [0, 0, 2]]) // `[0, 0, 1]` ("foo bar") is filtered out!
        )
        let tinyTagBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 0, 0], in: tinyLayout))
        let tinyFilteredBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 0, 1], in: tinyLayout))
        let tinyFoundBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 0, 2], in: tinyLayout))
        XCTAssertTrue(tinyTagBox.tiny && tinyFilteredBox.tiny && tinyFoundBox.tiny)
        XCTAssertEqual(TreeSheetsLayout.tinyLineColor(for: tinyTagBox, in: tinySheet), 0x00aa22)
        XCTAssertEqual(TreeSheetsLayout.tinyLineColor(for: tinyFilteredBox, in: tinySheet), 0xc0c0c0)
        XCTAssertEqual(TreeSheetsLayout.tinyLineColor(for: tinyFoundBox, in: tinySheet), 0x0000ff)
        let spansNonFast = TreeSheetsLayout.tinyLineWordSpans(for: tinyFilteredBox.lines[0], fast: false)
        XCTAssertEqual(spansNonFast.count, 2, "Non-fast tiny line 'foo bar' must split into 2 word micro-bars (upstream/src/text.h:958-974)")
        XCTAssertEqual(spansNonFast[0].start, 0.0)
        XCTAssertEqual(spansNonFast[0].end, 3.0)
        XCTAssertEqual(spansNonFast[1].start, 4.0)
        XCTAssertEqual(spansNonFast[1].end, 7.0)
        let spansFast = TreeSheetsLayout.tinyLineWordSpans(for: tinyFilteredBox.lines[0], fast: true)
        XCTAssertEqual(spansFast.count, 1)

        // 7. Evaluated formula breadcrumbs in `CanvasRenderScene` (`upstream/src/document.h:454`)
        doc.choose(GridSelection(grid: [3], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(2)) // view == [3, 0] -> ancestor [3] ("=6*7" -> "42") appears in breadcrumbs!
        let zoomedScene = view.controller.buildRenderScene(caretVisible: true)
        XCTAssertEqual(zoomedScene.formulaResults[[3]], "42")
        XCTAssertEqual(
            TreeSheetsLayout.breadcrumbs(for: zoomedScene.sheet, formulaResults: zoomedScene.formulaResults),
            ["42"],
            "Metal scene must evaluate formula breadcrumbs identically to PDF/SVG and C++ document.h:454"
        )
        XCTAssertTrue(doc.zoom(-2))

        // 8. Hyperlink cursor requires Cmd modifier (`upstream/src/document.h:501-505`, `tscanvas.h:268, 283`)
        var linkSheet = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: 60)
        linkSheet.root.modifyCell(at: [0]) { c in
            c.text = "OpenLink"
            c.links = [TextLink(start: 0, length: 8, internalLink: false, target: "https://example.org")]
        }
        let linkDoc = SheetDocument(doc: linkSheet, name: "link-cursor.cts")
        let linkController = CanvasInteractionController(document: linkDoc, configuration: cfg)
        let linkLayout = linkController.currentLayout()
        let linkBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: linkLayout))
        let linkCaret = TreeSheetsLayout.caretRect(in: linkBox, scalarIndex: 3, options: cfg.viewOptions)
        let linkViewPt = linkController.presentedCamera.documentToScreen(CGPoint(x: linkCaret.minX + 1.0, y: linkCaret.midY))
        XCTAssertEqual(linkController.cursor(at: linkViewPt, modifiers: [], isSpacePressed: false), .arrow, "Plain hover over hyperlink must show arrow cursor")
        XCTAssertEqual(linkController.cursor(at: linkViewPt, modifiers: [.command], isSpacePressed: false), .pointingHand, "Cmd+hover over hyperlink must show pointingHand cursor")
    }

    /// Wave 15: `MetalCanvasView` live hover status bar delegate notifications (`upstream/src/tscanvas.h:102-104`,
    /// `tsframe.h:2431-2462`) deduplicate pointer moves within the same cell, ignore thin lines, and reset on `mouseExited`/`mouseDown`.
    func testWave15MetalCanvasHoverStatusBarDeduplicationAndResetParity() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 60)
        sheet.root.grid![0, 0].text = "LeftCell"
        sheet.root.grid![1, 0].text = "RightCell"
        let doc = SheetDocument(doc: sheet, name: "hover-status.cts")

        var recordedHovers: [GridSelection?] = []
        let delegate = ClosureMetalCanvasDelegate(
            onHoverSelection: { _, sel in
                recordedHovers.append(sel)
            }
        )
        let cfg = CanvasHostConfiguration(viewOptions: ViewOptions(thin: true, hoverShadow: false))
        let view = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 360),
            document: doc,
            configuration: cfg,
            delegate: delegate
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        let initialFrames = view.renderedFrameCount

        let rootLayout = view.controller.currentLayout()
        let leftBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: rootLayout))
        let rightBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: rootLayout))

        func makeMoveEvent(at docPoint: CGPoint) throws -> NSEvent {
            let topLeftPt = view.controller.presentedCamera.documentToScreen(docPoint)
            let appKitPt = CGPoint(x: topLeftPt.x, y: view.bounds.height - topLeftPt.y)
            let winPt = view.convert(appKitPt, to: nil as NSView?)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: .mouseMoved,
                location: winPt,
                modifierFlags: [],
                timestamp: 1.0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 0,
                pressure: 0
            ))
        }

        // 1. Multiple pointer moves INSIDE the same cell `[0]` emit exactly ONE delegate callback (zero thrash!)
        //    and with `hoverShadow == false` trigger ZERO Metal redraws!
        let p0a = CGPoint(x: leftBox.x + leftBox.w * 0.35, y: leftBox.y + leftBox.h * 0.5)
        let p0b = CGPoint(x: leftBox.x + leftBox.w * 0.55, y: leftBox.y + leftBox.h * 0.5)
        let p0c = CGPoint(x: leftBox.x + leftBox.w * 0.65, y: leftBox.y + leftBox.h * 0.5)
        view.mouseMoved(with: try makeMoveEvent(at: p0a))
        view.mouseMoved(with: try makeMoveEvent(at: p0b))
        view.mouseMoved(with: try makeMoveEvent(at: p0c))
        XCTAssertEqual(recordedHovers, [GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)], "Moving within the same cell must emit exactly 1 hover status update")
        XCTAssertEqual(view.renderedFrameCount, initialFrames, "Hover status updates with hoverShadow=false must NOT thrash Metal rendering")

        // 2. Moving to cell `[1]` emits a single update for `[1]`
        let p1 = CGPoint(x: rightBox.x + rightBox.w * 0.5, y: rightBox.y + rightBox.h * 0.5)
        view.mouseMoved(with: try makeMoveEvent(at: p1))
        XCTAssertEqual(recordedHovers.count, 2)
        XCTAssertEqual(recordedHovers.last ?? nil, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))

        // 3. Moving onto the thin border between `[0]` and `[1]` must NOT emit a thin selection or clear the preview (`!doc->hover.Thin()`)
        let borderPt = CGPoint(x: leftBox.x + leftBox.w, y: leftBox.y + leftBox.h * 0.5)
        view.mouseMoved(with: try makeMoveEvent(at: borderPt))
        XCTAssertEqual(recordedHovers.count, 2, "Thin-border hover must not overwrite or clear status bar preview (upstream/src/tscanvas.h:102)")

        // 4. `mouseExited` clears hover preview (`nil`) so selection status is restored
        let exitEvent = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseExited,
            location: .zero,
            modifierFlags: [],
            timestamp: 2.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            trackingNumber: 1,
            userData: nil
        ))
        view.mouseExited(with: exitEvent)
        XCTAssertEqual(recordedHovers.count, 3)
        XCTAssertNil(recordedHovers.last!)

        // 5. Re-hovering `[0]` then clicking (`mouseDown`) clears hover preview (`UpdateStatus(doc->selected, true)`)
        view.mouseMoved(with: try makeMoveEvent(at: p0a))
        XCTAssertEqual(recordedHovers.count, 4)
        XCTAssertEqual(recordedHovers.last ?? nil, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        let topLeftClick = view.controller.presentedCamera.documentToScreen(p0a)
        let downEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: view.convert(CGPoint(x: topLeftClick.x, y: view.bounds.height - topLeftClick.y), to: nil as NSView?),
            modifierFlags: [],
            timestamp: 3.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1
        ))
        view.mouseDown(with: downEvent)
        XCTAssertEqual(recordedHovers.count, 5)
        XCTAssertNil(recordedHovers.last!, "mouseDown must clear hover status preview so selection status is restored")
    }

    func testWave16ExternalDragOutRightClickCmdDoubleClickAndShiftClickLCA() throws {
        // 1. `⌥⇧+Drag` (`A_DRAGANDDROP`) payload builder, `NSDraggingSource`, `A_COPYCT` plain-only clipboard (`upstream/src/tscanvas.h:88-90`, `document.h:1159-1196`)
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 40)
        var nested = try Grid(cols: 1, rows: 1)
        nested.cells[0].text = "InnerLeaf"
        sheet.root.grid![0, 0].text = "Alpha Beta"
        sheet.root.grid![0, 0].grid = nested
        sheet.root.grid![1, 0].text = "Second"

        let imgBytes = try makeSolidImageData(width: 24, height: 18, format: .png)
        let imgIdx = TreeSheetsPictures.pictureIndex(in: &sheet, picture: Picture(format: .png, scale: 1.0, bytes: imgBytes))
        sheet.root.grid![0, 1].text = ""
        sheet.root.grid![0, 1].image = imgIdx
        sheet.root.grid![1, 1].text = "Fourth"

        let doc = SheetDocument(doc: sheet)
        let harness = mountOffscreenCanvas(document: doc)
        let view = harness.view
        let layout = view.controller.currentLayout()

        // 1a. Multi-cell selection drag-out payload includes text, HTML, and structured CTS
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        let multiPayload = try XCTUnwrap(view.buildExternalDragPayload())
        XCTAssertTrue(multiPayload.plainText?.contains("Alpha Beta") == true)
        XCTAssertTrue(multiPayload.plainText?.contains("InnerLeaf") == true)
        XCTAssertTrue(multiPayload.htmlFragment?.contains("<table") == true)
        XCTAssertNotNil(multiPayload.ctsData)
        XCTAssertNil(multiPayload.imageData)
        let dragItems = view.makeExternalDraggingItems(for: multiPayload, origin: NSPoint(x: 40, y: 40))
        XCTAssertEqual(dragItems.count, 1)

        // 1b. With `flatCopy == true`, external drag-out skips nested subgrids (`upstream/src/document.h:1113, 1121`)
        var flatConfig = view.configuration
        flatConfig.flatCopy = true
        view.configuration = flatConfig
        let flatPayload = try XCTUnwrap(view.buildExternalDragPayload())
        XCTAssertEqual(flatPayload.plainText, "Alpha Beta\tSecond\n")
        XCTAssertFalse(flatPayload.plainText?.contains("InnerLeaf") == true)

        // 1c. Single image-only cell drag-out payload carries image bytes + CTS (no plain text) (`upstream/src/document.h:1162-1168`)
        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))
        let imgPayload = try XCTUnwrap(view.buildExternalDragPayload())
        XCTAssertNil(imgPayload.plainText)
        XCTAssertNil(imgPayload.htmlFragment)
        XCTAssertEqual(imgPayload.imageData, imgBytes)
        XCTAssertEqual(imgPayload.imageFormat, .png)
        XCTAssertNotNil(imgPayload.ctsData)
        XCTAssertEqual(view.makeExternalDraggingItems(for: imgPayload, origin: NSPoint(x: 20, y: 20)).count, 1)

        // 1d. Inline text edit selection drag-out carries ONLY the selected text slice (`upstream/src/document.h:1170-1175`)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.begin(.offset(0))
        doc.editing?.caret = Caret(start: 6, end: 10, backward: false) // "Beta"
        let editPayload = try XCTUnwrap(view.buildExternalDragPayload())
        XCTAssertEqual(editPayload.plainText, "Beta")
        XCTAssertNil(editPayload.htmlFragment)
        XCTAssertNil(editPayload.ctsData)
        doc.finish()

        // 1e. `⌥⇧+mouseDown` preserves the existing selection without altering it (`upstream/src/tscanvas.h:88-90, 207-218`)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        let boxFourth = try XCTUnwrap(TreeSheetsLayout.box(for: [3], in: layout))
        let fourthPt = CGPoint(x: boxFourth.x + boxFourth.w * 0.5, y: boxFourth.y + boxFourth.h * 0.5)
        let fourthWin = view.windowPoint(forDocumentPoint: fourthPt)
        view.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: fourthWin,
            modifierFlags: [.option, .shift],
            timestamp: 1.0,
            windowNumber: harness.window.windowNumber,
            context: nil,
            eventNumber: 101,
            clickCount: 1,
            pressure: 1.0
        )))
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1), "Alt+Shift+Click must preserve existing selection for A_DRAGANDDROP")
        view.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: fourthWin,
            modifierFlags: [.option, .shift],
            timestamp: 1.05,
            windowNumber: harness.window.windowNumber,
            context: nil,
            eventNumber: 101,
            clickCount: 1,
            pressure: 0.0
        )))

        // 1f. `A_COPYCT` via `MetalCanvasView.copyToPasteboard(mode: .continuousText)` writes plain text only (no CTS) (`document.h:1181-1196`)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        view.copyToPasteboard(mode: .continuousText)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Alpha Beta Second ")
        XCTAssertNil(NSPasteboard.general.data(forType: MetalCanvasView.structuredPasteboardType), "COPYCT must not place structured CTS data on pasteboard")

        // 2. Right-click inside primary selection, inside nested subgrid of primary, inside extraSelection, and outside (`upstream/src/tscanvas.h:243`, `document.h:1565`)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.extraSelections = [GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1)]
        let freshLayout = view.controller.currentLayout()
        let nestedBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0, 0], in: freshLayout))
        let nestedPt = CGPoint(x: nestedBox.x + nestedBox.w * 0.5, y: nestedBox.y + nestedBox.h * 0.5)
        let extraBox = try XCTUnwrap(TreeSheetsLayout.box(for: [3], in: freshLayout))
        let extraPt = CGPoint(x: extraBox.x + extraBox.w * 0.5, y: extraBox.y + extraBox.h * 0.5)
        let outsideBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: freshLayout))
        let outsidePt = CGPoint(x: outsideBox.x + outsideBox.w * 0.5, y: outsideBox.y + outsideBox.h * 0.5)

        func rightClick(at docPt: CGPoint) throws {
            let winPt = view.windowPoint(forDocumentPoint: docPt)
            let ev = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: 2.0,
                windowNumber: harness.window.windowNumber,
                context: nil,
                eventNumber: 102,
                clickCount: 1,
                pressure: 1.0
            ))
            _ = view.menu(for: ev)
        }
        try rightClick(at: nestedPt)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), "Right-click inside subgrid of primary selection must preserve selection")
        XCTAssertEqual(doc.extraSelections, [GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1)])

        try rightClick(at: extraPt)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), "Right-click inside extraSelection must preserve multi-selection")
        XCTAssertEqual(doc.extraSelections, [GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1)])

        try rightClick(at: outsidePt)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1), "Right-click outside selection must select clicked cell")
        XCTAssertTrue(doc.extraSelections.isEmpty)

        // 3. `Cmd+DoubleClick` & `Cmd+Shift+DoubleClick` (`upstream/src/tscanvas.h:250-256`, `document.h:1057-1096`)
        var foldSheet = Sheet.makeEmpty(cols: 1, rows: 3, defaultWidth: 40)
        for r in 0..<3 {
            var inner = try Grid(cols: 1, rows: 1)
            inner.cells[0].text = "Leaf\(r)"
            var mid = try Grid(cols: 1, rows: 1)
            mid.cells[0].text = "Mid\(r)"
            mid.cells[0].grid = inner
            foldSheet.root.grid![0, r].text = "Row\(r)"
            foldSheet.root.grid![0, r].grid = mid
        }
        let foldDoc = SheetDocument(doc: foldSheet)
        let foldHarness = mountOffscreenCanvas(document: foldDoc)
        let foldView = foldHarness.view
        let foldCtrl = foldView.controller

        // 3a. Cmd+DoubleClick folds Row0, then Cmd+DoubleClick directly on Row0's fold badge unfolds it!
        let row0Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: foldCtrl.currentLayout()))
        let row0HeaderPt = foldCtrl.presentedCamera.documentToScreen(CGPoint(x: row0Box.x + 12, y: row0Box.y + 8))
        _ = foldCtrl.handlePointerDown(at: row0HeaderPt, modifiers: [.command], clickCount: 1)
        _ = foldCtrl.handlePointerUp(at: row0HeaderPt)
        _ = foldCtrl.handlePointerDown(at: row0HeaderPt, modifiers: [.command], clickCount: 2)
        XCTAssertEqual(foldDoc.doc.cell(at: [0])?.grid?.folded, true, "Cmd+DoubleClick must fold target subgrid")

        let foldedRow0Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: foldCtrl.currentLayout()))
        let badgeFrame = try XCTUnwrap(TreeSheetsLayout.imageOrBadgeFrame(in: foldedRow0Box))
        let badgeScreenPt = foldCtrl.presentedCamera.documentToScreen(CGPoint(x: badgeFrame.midX, y: badgeFrame.midY))
        _ = foldCtrl.handlePointerDown(at: badgeScreenPt, modifiers: [.command], clickCount: 2)
        XCTAssertEqual(foldDoc.doc.cell(at: [0])?.grid?.folded, false, "Cmd+DoubleClick on fold badge must unfold (upstream/src/document.h:1077-1086)")

        // 3b. Cmd+Shift+DoubleClick on Row2 while Row0 (1x1) was selected must fold ONLY Row2 recursively (NOT Row0/Row1!)
        foldDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        let row2Box = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: foldCtrl.currentLayout()))
        let row2Pt = foldCtrl.presentedCamera.documentToScreen(CGPoint(x: row2Box.x + 12, y: row2Box.y + 8))
        _ = foldCtrl.handlePointerDown(at: row2Pt, modifiers: [.command, .shift], clickCount: 1)
        _ = foldCtrl.handlePointerUp(at: row2Pt)
        _ = foldCtrl.handlePointerDown(at: row2Pt, modifiers: [.command, .shift], clickCount: 2)
        XCTAssertEqual(foldDoc.doc.cell(at: [0])?.grid?.folded, false, "Cmd+Shift+DoubleClick on Row2 must not fold unrelated Row0")
        XCTAssertEqual(foldDoc.doc.cell(at: [1])?.grid?.folded, false, "Cmd+Shift+DoubleClick on Row2 must not fold unrelated Row1")
        XCTAssertEqual(foldDoc.doc.cell(at: [2])?.grid?.folded, true, "Cmd+Shift+DoubleClick must fold Row2")
        XCTAssertEqual(foldDoc.doc.cell(at: [2, 0])?.grid?.folded, true, "Cmd+Shift+DoubleClick must fold Row2 recursively")
    }
}
