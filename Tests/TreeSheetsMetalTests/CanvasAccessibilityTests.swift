import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

private typealias Picture = TreeSheetsCore.Picture

@MainActor
final class CanvasAccessibilityTests: XCTestCase {

    private struct CanvasHarness {
        let window: NSWindow
        let view: MetalCanvasView
        let delegate: ClosureMetalCanvasDelegate
    }

    private func locateExamplesDirectory(file: StaticString = #filePath) throws -> URL {
        let candidates: [URL] = [
            URL(fileURLWithPath: "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet/upstream/TS/examples"),
            URL(fileURLWithPath: "\(file)")
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("treesheet/upstream/TS/examples"),
            URL(fileURLWithPath: "\(file)")
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("treesheet/upstream/TS/examples")
        ]
        for candidate in candidates {
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("personel_file.cts").path) {
                return candidate.standardizedFileURL
            }
        }
        throw XCTSkip("Reference examples directory not found.")
    }

    private func loadExampleDocument(_ filename: String) throws -> SheetDocument {
        let dir = try locateExamplesDirectory()
        let url = dir.appendingPathComponent(filename)
        let bytes = try Data(contentsOf: url)
        let sheet = try TreeSheetsCTS.readCTS(bytes)
        return SheetDocument(doc: sheet, name: filename, fileURL: url)
    }

    private func mountOffscreenCanvas(
        document: SheetDocument,
        configuration: CanvasHostConfiguration = CanvasHostConfiguration(),
        size: NSSize = NSSize(width: 960, height: 640)
    ) -> CanvasHarness {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false

        let delegate = ClosureMetalCanvasDelegate()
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

    // MARK: - 1. `personel_file.cts`: Role, Zoom Breadcrumb Label, Formula/Note/Photo/Folded Value & Notifications

    func testPersonelFileAccessibilityRoleZoomBreadcrumbsAndCellMetadata() throws {
        let doc = try loadExampleDocument("personel_file.cts")
        // Ensure deterministic starting view at Overview root and cell (0, 0)
        doc.doc.view = []
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        let harness = mountOffscreenCanvas(document: doc)
        defer { harness.window.close() }
        let view = harness.view

        // 1. Core `NSAccessibility` element identity & role
        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityRole(), .table)
        XCTAssertNil(view.accessibilitySelectedText(), "Not inline-editing yet, so selected text should be nil")
        XCTAssertEqual(view.accessibilitySelectedTextRange().location, NSNotFound)

        // 2. Initial `accessibilityLabel()` at Overview
        let rootLabel = try XCTUnwrap(view.accessibilityLabel())
        XCTAssertTrue(rootLabel.contains("personel_file.cts"), "Expected document title in label: \(rootLabel)")
        XCTAssertTrue(rootLabel.contains("Overview"), "Expected Overview breadcrumb at root: \(rootLabel)")
        XCTAssertFalse(rootLabel.contains("Personel File"), "Should not include zoomed child breadcrumb at root: \(rootLabel)")

        // Root cell `[0]` ("Personel File") summary includes coordinates + title + subgrid metadata
        let rootValue = try XCTUnwrap(view.accessibilityValue() as? String)
        XCTAssertTrue(rootValue.contains("(1, 1)"), "Expected 1-based cell coordinates in value: \(rootValue)")
        XCTAssertTrue(rootValue.contains("Personel File"), "Expected cell title in value: \(rootValue)")
        XCTAssertTrue(rootValue.contains("Subgrid"), "Expected subgrid metadata on root Personel File cell: \(rootValue)")

        // 3. Zoom into `[0]` ("Personel File") and verify `accessibilityLabel()` updates (`Overview` -> `Personel File`)
        view.clearRecordedAccessibilityNotifications()
        XCTAssertTrue(view.executeEditCommand("ZOOMIN"))

        let zoomedLabel = try XCTUnwrap(view.accessibilityLabel())
        XCTAssertTrue(
            zoomedLabel.contains("Overview › Personel File"),
            "Expected breadcrumb update 'Overview › Personel File' after zoom, got: \(zoomedLabel)"
        )
        XCTAssertTrue(
            view.postedAccessibilityNotifications.contains(.titleChanged),
            "Expected .titleChanged notification when zoomed view breadcrumb updates"
        )

        // Zoom back out and verify breadcrumb returns cleanly to Overview
        XCTAssertTrue(view.executeEditCommand("ZOOMOUT"))
        let restoredLabel = try XCTUnwrap(view.accessibilityLabel())
        XCTAssertEqual(restoredLabel, rootLabel)

        // 4. Find a photo-bearing cell inside `personel_file.cts` and verify pixel dimensions in `accessibilityValue()`
        var photoCellPath: CellPath? = nil
        doc.doc.root.walk { cell, path in
            if photoCellPath == nil && !path.isEmpty && cell.image >= 0 && cell.image < doc.doc.images.count {
                photoCellPath = path
            }
        }
        let targetPhotoPath = try XCTUnwrap(photoCellPath, "Expected embedded photo cell in personel_file.cts")
        let photoCell = try XCTUnwrap(doc.doc.cell(at: targetPhotoPath))
        let expectedPixels = TreeSheetsPictures.pixels(doc.doc.images[photoCell.image])
        XCTAssertGreaterThan(expectedPixels.width, 0)
        XCTAssertGreaterThan(expectedPixels.height, 0)

        view.clearRecordedAccessibilityNotifications()
        doc.choose(doc.doc.selectionFor(path: targetPhotoPath))
        view.requestRender()

        let photoValue = try XCTUnwrap(view.accessibilityValue() as? String)
        XCTAssertTrue(
            photoValue.contains("Image \(expectedPixels.width)×\(expectedPixels.height) px"),
            "Expected image pixel dimensions in accessibilityValue(), got: \(photoValue)"
        )
        XCTAssertTrue(
            view.postedAccessibilityNotifications.contains(.selectedChildrenChanged),
            "Expected .selectedChildrenChanged notification when cell selection moves"
        )
        XCTAssertTrue(
            view.postedAccessibilityNotifications.contains(.valueChanged),
            "Expected .valueChanged notification when selected cell summary changes"
        )

        // 5. Formula evaluation, Note summary, Folded subgrid, and Multi-cell `[w×h]` range in `accessibilityValue()`
        doc.change {
            doc.doc.root.modifyCell(at: [0, 0]) { cell in
                cell.text = "=20+22"
                cell.type = 6
                cell.note = "Confidential HR record\nSecond line"
                if cell.grid == nil {
                    cell.grid = try? Grid(cols: 2, rows: 3)
                }
                cell.grid?.folded = true
            }
        }
        doc.choose(doc.doc.selectionFor(path: [0, 0]))
        view.requestRender()

        let richValue = try XCTUnwrap(view.accessibilityValue() as? String)
        XCTAssertTrue(richValue.contains("42 (=20+22)"), "Expected evaluated formula & expression in value: \(richValue)")
        XCTAssertTrue(richValue.contains("Note: Confidential HR record Second line"), "Expected note summary in value: \(richValue)")
        XCTAssertTrue(richValue.contains("Folded subgrid"), "Expected folded subgrid info in value: \(richValue)")

        // R079: Zooming into formula-titled cell `[0, 0]` exposes evaluated title `"42"` in `accessibilityLabel()`!
        doc.doc.view = [0, 0]
        view.requestRender()
        let formulaCrumbLabel = try XCTUnwrap(view.accessibilityLabel())
        XCTAssertTrue(
            formulaCrumbLabel.contains("Overview › Personel File › 42"),
            "Expected evaluated formula title in zoomed accessibilityLabel(), got: \(formulaCrumbLabel)"
        )

        // Multi-cell range selection `[w×h]`
        doc.doc.view = [0]
        if let subGrid = doc.doc.cell(at: [0])?.grid, subGrid.cols >= 1, subGrid.rows >= 2 {
            let rangeW = min(2, subGrid.cols)
            let rangeH = min(2, subGrid.rows)
            doc.choose(GridSelection(grid: [0], x: 0, y: 0, w: rangeW, h: rangeH))
            view.requestRender()
            let rangeValue = try XCTUnwrap(view.accessibilityValue() as? String)
            XCTAssertTrue(
                rangeValue.contains("[\(rangeW)×\(rangeH)]"),
                "Expected multi-cell range [\(rangeW)×\(rangeH)] in accessibilityValue(), got: \(rangeValue)"
            )
        }
    }

    // MARK: - 2. `tutorial-zh.cts`: Live Inline Editing, Selection Ranges & Chinese Pinyin IME Accessibility

    func testTutorialZhAccessibilityInlineEditingAndChineseIMESelection() throws {
        let doc = try loadExampleDocument("tutorial-zh.cts")
        doc.doc.view = []
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        let harness = mountOffscreenCanvas(document: doc)
        defer { harness.window.close() }
        let view = harness.view

        // 1. Verify Chinese tutorial title, root banner image cell `(0, 0)`, and Chinese section cell breadcrumb
        let initialLabel = try XCTUnwrap(view.accessibilityLabel())
        XCTAssertTrue(initialLabel.contains("tutorial-zh.cts"), "Expected tutorial-zh.cts in label: \(initialLabel)")
        XCTAssertTrue(initialLabel.contains("Overview"), "Expected Overview in label: \(initialLabel)")

        let bannerValue = try XCTUnwrap(view.accessibilityValue() as? String)
        XCTAssertTrue(bannerValue.contains("(1, 1)"), "Expected (1, 1) coordinates on banner cell: \(bannerValue)")
        XCTAssertTrue(bannerValue.contains("Image 507×156 px"), "Expected logo image pixel dimensions in tutorial-zh.cts: \(bannerValue)")

        // Locate a top-level Chinese section cell with non-empty text and subgrid in `tutorial-zh.cts`
        var chineseSectionPath: CellPath? = nil
        if let rootGrid = doc.doc.root.grid {
            for idx in 0..<rootGrid.cells.count {
                let candidate = rootGrid.cells[idx]
                if !candidate.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && candidate.grid != nil {
                    chineseSectionPath = [idx]
                    break
                }
            }
        }
        let zhPath = try XCTUnwrap(chineseSectionPath, "Expected non-empty Chinese section cell in tutorial-zh.cts")
        doc.choose(doc.doc.selectionFor(path: zhPath))
        view.requestRender()

        let zhCellText = try XCTUnwrap(doc.one?.text)
        let gridModeValue = try XCTUnwrap(view.accessibilityValue() as? String)
        XCTAssertTrue(gridModeValue.contains(zhCellText), "Expected Chinese cell text in grid value: \(gridModeValue)")

        // Zoom into `zhPath` on `tutorial-zh.cts` and verify Chinese section breadcrumb in `accessibilityLabel()`
        XCTAssertTrue(view.executeEditCommand("ZOOMIN"))
        let zhZoomLabel = try XCTUnwrap(view.accessibilityLabel())
        let firstLine = zhCellText.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        XCTAssertFalse(firstLine.isEmpty)
        XCTAssertTrue(zhZoomLabel.contains("Overview › \(firstLine)"), "Expected Chinese breadcrumb 'Overview › \(firstLine)' in \(zhZoomLabel)")
        XCTAssertTrue(view.executeEditCommand("ZOOMOUT"))

        // 2. Prepare a dedicated cell with CJK + Emoji text `"你好世界"` and begin inline editing (`.all`)
        doc.change {
            doc.doc.root.modifyCell(at: [0]) { cell in
                TreeSheetsRichText.updateText(&cell, next: "你好世界")
            }
        }
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        view.requestRender()

        view.clearRecordedAccessibilityNotifications()
        doc.begin(.all)
        view.requestRender()

        // While inline editing, `accessibilityValue()` is the live editing text (`"你好世界"`)
        XCTAssertEqual(view.accessibilityValue() as? String, "你好世界")
        XCTAssertEqual(view.accessibilitySelectedTextRange(), NSRange(location: 0, length: 4))
        XCTAssertEqual(view.accessibilitySelectedText(), "你好世界")
        XCTAssertEqual(view.accessibilityNumberOfCharacters(), 4)
        XCTAssertEqual(view.accessibilityString(for: NSRange(location: 1, length: 2)), "好世")
        XCTAssertTrue(view.postedAccessibilityNotifications.contains(.valueChanged))
        XCTAssertTrue(view.postedAccessibilityNotifications.contains(.selectedTextChanged))

        // Move caret to UTF-16 offset 2 (`"你好|世界"`) and select `"世界"` (`location: 2, length: 2`)
        view.clearRecordedAccessibilityNotifications()
        doc.editing?.caret = Caret(start: 2, end: 4, backward: false)
        view.requestRender()
        XCTAssertEqual(view.accessibilitySelectedTextRange(), NSRange(location: 2, length: 2))
        XCTAssertEqual(view.accessibilitySelectedText(), "世界")
        XCTAssertTrue(view.postedAccessibilityNotifications.contains(.selectedTextChanged))

        // Collapse caret at offset 2 (`"你好|世界"`) and start Chinese Pinyin IME composition (`"树表"`)
        doc.editing?.caret = Caret(start: 2, end: 2, backward: false)
        view.requestRender()
        XCTAssertEqual(view.accessibilitySelectedTextRange(), NSRange(location: 2, length: 0))
        XCTAssertEqual(view.accessibilitySelectedText(), "")

        view.clearRecordedAccessibilityNotifications()
        view.setMarkedText(
            "树表",
            selectedRange: NSRange(location: 0, length: 2),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        // Live IME preview is `"你好树表世界"`, with active IME clause `"树表"` selected at UTF-16 `(2, 2)`
        XCTAssertEqual(view.accessibilityValue() as? String, "你好树表世界")
        XCTAssertEqual(view.accessibilitySelectedTextRange(), NSRange(location: 2, length: 2))
        XCTAssertEqual(view.accessibilitySelectedText(), "树表")
        XCTAssertTrue(view.postedAccessibilityNotifications.contains(.valueChanged))
        XCTAssertTrue(view.postedAccessibilityNotifications.contains(.selectedTextChanged))

        // Narrow IME candidate clause selection to second character `"表"` (`selectedRange: (1, 1)`)
        view.setMarkedText(
            "树表",
            selectedRange: NSRange(location: 1, length: 1),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertEqual(view.accessibilityValue() as? String, "你好树表世界")
        XCTAssertEqual(view.accessibilitySelectedTextRange(), NSRange(location: 3, length: 1))
        XCTAssertEqual(view.accessibilitySelectedText(), "表")

        // Commit IME marked text via `insertText`
        view.insertText("树表", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.accessibilityValue() as? String, "你好树表世界")
        XCTAssertEqual(view.accessibilitySelectedTextRange(), NSRange(location: 4, length: 0))
        XCTAssertEqual(view.accessibilitySelectedText(), "")

        // Finish inline editing -> returns to rich cell summary mode
        doc.finish(cancel: false)
        view.requestRender()
        XCTAssertNil(view.accessibilitySelectedText())
        XCTAssertEqual(view.accessibilitySelectedTextRange().location, NSNotFound)
        let committedSummary = try XCTUnwrap(view.accessibilityValue() as? String)
        XCTAssertTrue(committedSummary.contains("(1, 1)"))
        XCTAssertTrue(committedSummary.contains("你好树表世界"))
    }

    // MARK: - 3. Child Cell Accessibility Elements & Context Menu Checkmarks (`R086`)

    func testChildCellAccessibilityElementsAndContextMenuCheckmarksR086() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = "Urgent"
        sheet.root.grid?.cells[0].style = TextStyleFlags.bold.rawValue
        sheet.root.grid?.cells[1].text = "Normal"
        sheet.setTag("Urgent", background: 0xffe0e0, foreground: 0x990000)
        sheet.setTag("Done", background: 0xe0ffe0, foreground: 0x006600)

        let doc = SheetDocument(doc: sheet, name: "tasks.cts")
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        let harness = mountOffscreenCanvas(document: doc)
        defer { harness.window.close() }
        let view = harness.view

        // 1. Child cell accessibility elements
        let children = try XCTUnwrap(view.accessibilityChildren() as? [CanvasCellAccessibilityElement])
        XCTAssertEqual(children.count, 4)
        XCTAssertEqual(children[0].accessibilityRole(), .cell)
        XCTAssertEqual(children[0].accessibilityLabel(), "Cell (1, 1)")
        XCTAssertTrue(((children[0].accessibilityValue() as? String) ?? "").contains("Urgent"))
        XCTAssertTrue(children[0].isAccessibilitySelected())
        XCTAssertFalse(children[1].isAccessibilitySelected())
        XCTAssertGreaterThan(children[1].accessibilityFrame().width, 1.0)
        XCTAssertGreaterThan(children[1].accessibilityFrame().height, 1.0)

        let selectedOnly = try XCTUnwrap(view.accessibilitySelectedChildren() as? [CanvasCellAccessibilityElement])
        XCTAssertEqual(selectedOnly.count, 1)
        XCTAssertEqual(selectedOnly[0].cellPath, [0])

        // Performing `accessibilityPerformPress()` on cell (2, 1) moves selection to `[1]` and emits notifications
        view.clearRecordedAccessibilityNotifications()
        XCTAssertTrue(children[1].accessibilityPerformPress())
        XCTAssertEqual(doc.onePath, [1])
        XCTAssertTrue(((view.accessibilityValue() as? String) ?? "").contains("Normal"))
        XCTAssertTrue(view.postedAccessibilityNotifications.contains(.selectedChildrenChanged))

        // 2. Context menu checkmarks (`R086`): select `[0]` ("Urgent", bold) and verify Bold + Tag checkmarks
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        view.requestRender()
        let cellDocPoint = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: view.controller.currentLayout())).frame
        let clickWinPt = view.windowPoint(forDocumentPoint: CGPoint(x: cellDocPoint.midX, y: cellDocPoint.midY))
        let rightClick = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: clickWinPt,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: harness.window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0
            )
        )
        let menu = try XCTUnwrap(view.menu(for: rightClick))
        let boldItem = try XCTUnwrap(menu.items.first(where: { $0.title == "Bold" }))
        let italicItem = try XCTUnwrap(menu.items.first(where: { $0.title == "Italic" }))
        XCTAssertEqual(boldItem.state, .on, "R086: Expected Bold menu item checked (.on)")
        XCTAssertEqual(italicItem.state, .off, "R086: Expected Italic menu item unchecked (.off)")

        let tagsSubmenu = try XCTUnwrap(menu.items.first(where: { $0.title == "Tags" })?.submenu)
        let urgentTagItem = try XCTUnwrap(tagsSubmenu.items.first(where: { $0.title == "Urgent" }))
        let doneTagItem = try XCTUnwrap(tagsSubmenu.items.first(where: { $0.title == "Done" }))
        XCTAssertEqual(urgentTagItem.state, .on, "R086: Matching tag on selected cell should be checked (.on)")
        XCTAssertEqual(doneTagItem.state, .off, "R086: Non-matching tag should be unchecked (.off)")

        // Multi-selecting `[0]` ("Urgent", bold) + `[1]` ("Normal", unbolded) produces `.mixed` state (`R086` + `R096`)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        view.requestRender()
        let mixedMenu = try XCTUnwrap(view.menu(for: rightClick))
        let mixedBold = try XCTUnwrap(mixedMenu.items.first(where: { $0.title == "Bold" }))
        let mixedUrgent = try XCTUnwrap(mixedMenu.items.first(where: { $0.title == "Tags" })?.submenu?.items.first(where: { $0.title == "Urgent" }))
        XCTAssertEqual(mixedBold.state, .mixed)
        XCTAssertEqual(mixedUrgent.state, .mixed)
    }
}
