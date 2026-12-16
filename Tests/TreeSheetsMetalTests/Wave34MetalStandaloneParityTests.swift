import AppKit
import XCTest
import TreeSheetsCore
import TreeSheetsMetal

/// Wave 34 standalone `MetalCanvasView` parity tests verifying:
/// 1. `copyToPasteboard` (`.normal`, `.withImages`, `.continuousText`) and `cutToPasteboard` exact C++
///    `NoThin()` & collapsed-caret `"No text selected."` guards (`upstream/src/document.h:3105-3128`).
/// 2. Live `A_MARK*` keyboard shortcut dispatch (`⌘⌥D/O/A/R/./,`) on standalone `MetalCanvasView`
///    (`upstream/src/tsframe.h:846-852`).
@MainActor
final class Wave34MetalStandaloneParityTests: XCTestCase {

    private func makeKeyEvent(
        characters: String,
        charactersIgnoringModifiers: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    func testStandaloneCanvasCopyCutGuardsAndMarkShortcuts() throws {
        _ = NSApplication.shared
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2), name: "wave34-metal.cts")
        doc.doc.root.modifyCell(at: [0]) { $0.text = "Hello World" }
        doc.doc.root.modifyCell(at: [1]) { $0.text = "Second" }

        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: doc,
            configuration: CanvasHostConfiguration()
        )
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // 1. Thin selection -> exact C++ NoThin() without touching pasteboard or document
        pb.clearContents()
        pb.setString("PreserveMe", forType: .string)
        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))

        for mode in [CopyMode.normal, .withImages, .continuousText] {
            let msg = canvas.copyToPasteboard(mode: mode, pasteboard: pb)
            XCTAssertEqual(msg, "This operation doesn't work on thin selections.")
            XCTAssertEqual(canvas.lastStatusMessage, "This operation doesn't work on thin selections.")
            XCTAssertEqual(pb.string(forType: .string), "PreserveMe")
        }
        let cutThinMsg = canvas.cutToPasteboard(pasteboard: pb)
        XCTAssertEqual(cutThinMsg, "This operation doesn't work on thin selections.")
        XCTAssertEqual(canvas.lastStatusMessage, "This operation doesn't work on thin selections.")
        XCTAssertEqual(pb.string(forType: .string), "PreserveMe")
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "Hello World")

        // 2. Collapsed inline-edit caret -> exact C++ "No text selected." without touching pasteboard or cell
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.begin(.end)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.caret.start, doc.editing?.caret.end)

        for mode in [CopyMode.normal, .withImages, .continuousText] {
            let msg = canvas.copyToPasteboard(mode: mode, pasteboard: pb)
            XCTAssertEqual(msg, "No text selected.")
            XCTAssertEqual(canvas.lastStatusMessage, "No text selected.")
            XCTAssertEqual(pb.string(forType: .string), "PreserveMe")
        }
        let cutCollapsedMsg = canvas.cutToPasteboard(pasteboard: pb)
        XCTAssertEqual(cutCollapsedMsg, "No text selected.")
        XCTAssertEqual(canvas.lastStatusMessage, "No text selected.")
        XCTAssertEqual(pb.string(forType: .string), "PreserveMe")
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "Hello World")

        // 3. Non-collapsed inline-edit selection -> copy & cut succeed and clear lastStatusMessage
        doc.editing?.caret = Caret(start: 6, end: 11, backward: false)
        XCTAssertNil(canvas.copyToPasteboard(mode: .normal, pasteboard: pb))
        XCTAssertNil(canvas.lastStatusMessage)
        XCTAssertEqual(pb.string(forType: .string), "World")

        XCTAssertNil(canvas.cutToPasteboard(pasteboard: pb))
        XCTAssertNil(canvas.lastStatusMessage)
        XCTAssertEqual(pb.string(forType: .string), "World")
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "Hello ")
        doc.finish()

        // 4. Standalone MetalCanvasView A_MARK* shortcuts (`⌘⌥O/A/R/./,/D`)
        // Set cell text to known operation `"sum"` so `MARKCODE` infers `CT_CODE (1)` (`document.h:3278-3295`).
        doc.doc.root.modifyCell(at: [0]) { $0.text = "sum" }
        // Cell types (`EditCommands.cellTypeCommands`): CT_DATA=0, CT_CODE=1, CT_VARD=2, CT_VIEWH=3, CT_VARU=4, CT_VIEWV=5
        let markKeys: [(chars: String, raw: String, keyCode: UInt16, expectedType: UInt8)] = [
            ("ø", "o", 31, 1), // CT_CODE (A_MARKCODE)
            ("å", "a", 0, 2),  // CT_VARD (A_MARKVARD)
            ("®", "r", 15, 4), // CT_VARU (A_MARKVARU)
            ("≥", ".", 47, 3), // CT_VIEWH (A_MARKVIEWH)
            ("≤", ",", 43, 5), // CT_VIEWV (A_MARKVIEWV)
            ("∂", "d", 2, 0)   // CT_DATA (A_MARKDATA)
        ]
        for mk in markKeys {
            let ev = try makeKeyEvent(
                characters: mk.chars,
                charactersIgnoringModifiers: mk.raw,
                keyCode: mk.keyCode,
                modifiers: [.command, .option]
            )
            canvas.keyDown(with: ev)
            XCTAssertEqual(doc.one?.type, mk.expectedType, "⌘⌥\(mk.raw) must set cell.type = \(mk.expectedType)")
        }
    }
}
