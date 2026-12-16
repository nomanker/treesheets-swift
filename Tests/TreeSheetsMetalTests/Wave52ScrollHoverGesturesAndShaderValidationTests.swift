import AppKit
import CoreGraphics
import Foundation
import Metal
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 52 Metal Canvas & PluginKit Shader Validation tests covering:
/// 1. Stationary-cursor `scrollWheel` panning (`CursorScroll` parity with `upstream/src/tscanvas.h:391-394`):
///    scrolling cells beneath a fixed pointer updates `canvas(_:didHoverSelection:)`, tooltip, and cursor icon.
/// 2. Native macOS 5-button mouse side buttons (`buttonNumber == 3` -> `VIEWBACK`, `buttonNumber == 4` -> `VIEWFORWARD`,
///    `buttonNumber == 2` -> middle-pan only) and horizontal swipe gestures (`deltaX > 0` -> `VIEWBACK`, `deltaX < 0` -> `VIEWFORWARD`).
/// 3. Live Metal shader compile validation (`TreeSheetsMetalShaders.validateCustomTransitionShader`) for valid MSL,
///    broken MSL syntax, missing entry points, FNV-1a cache invalidation, `HierarchyTransitionPluginLoader` diagnostics,
///    and zero-crash fallback rendering in `TreeSheetsMetalRenderer`.
final class Wave52ScrollHoverGesturesAndShaderValidationTests: XCTestCase {

    @MainActor
    private final class Wave52SpyDelegate: MetalCanvasDelegate {
        var activatedCount: Int = 0
        var hoveredSelections: [GridSelection?] = []
        var requestedCommands: [(id: String, recursive: Bool)] = []
        var handlesCanvasCommands: Bool = true

        func canvasDidActivate(_ document: SheetDocument) {
            activatedCount += 1
        }

        func canvas(_ document: SheetDocument, didHoverSelection selection: GridSelection?) {
            hoveredSelections.append(selection)
        }

        func canvas(_ document: SheetDocument, didRequestCommand commandID: String, recursive: Bool) {
            requestedCommands.append((commandID, recursive))
        }
    }

    private func makeTallScrollableSheet() -> Sheet {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 32)
        sheet.root.grid?.widths = [180, 180]
        for row in 0..<32 {
            let leftIdx = row * 2
            let rightIdx = row * 2 + 1
            if row == 10 {
                let urlText = "https://treesheets.org/wave52"
                sheet.root.grid?.cells[leftIdx].text = urlText
                sheet.root.grid?.cells[leftIdx].links = [
                    TextLink(start: 0, length: urlText.count, internalLink: false, target: urlText)
                ]
                sheet.root.grid?.cells[leftIdx].note = "Wave 52 Link Note"
            } else {
                sheet.root.grid?.cells[leftIdx].text = "Row \(row) Alpha"
                sheet.root.grid?.cells[leftIdx].note = "Note \(row)"
            }
            sheet.root.grid?.cells[rightIdx].text = "Row \(row) Beta"
        }
        sheet.view = []
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        return sheet
    }

    private func makeTwoLevelSheet() throws -> Sheet {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid?.cells[0].text = "Parent"
        sheet.root.grid?.cells[0].background = 0xdbeafe
        sheet.root.grid?.cells[1].text = "Sibling"
        sheet.root.grid?.cells[1].background = 0xfef3c7
        var sub = try Grid(cols: 2, rows: 1)
        sub.widths = [80, 80]
        sub.cells[0].text = "Child A"
        sub.cells[0].background = 0xffd6d6
        sub.cells[1].text = "Child B"
        sub.cells[1].background = 0xd3f9d8
        sheet.root.grid?.cells[0].grid = sub
        sheet.view = []
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        return sheet
    }

    private func makeOtherMouseEvent(
        type: NSEvent.EventType,
        location: NSPoint,
        buttonNumber: Int
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type,
                location: location,
                modifierFlags: [],
                timestamp: 1.0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0
            ).flatMap { base in
                guard let cg = base.cgEvent else { return nil }
                cg.setIntegerValueField(.mouseEventButtonNumber, value: Int64(buttonNumber))
                return NSEvent(cgEvent: cg)
            }
        )
    }

    private func makeScrollWheelEvent(
        deltaX: Int32,
        deltaY: Int32,
        windowPoint: NSPoint,
        modifiers: CGEventFlags = []
    ) throws -> NSEvent {
        let cg = try XCTUnwrap(
            CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: deltaY,
                wheel2: deltaX,
                wheel3: 0
            )
        )
        cg.flags = modifiers
        // `NSEvent(cgEvent:)` derives `locationInWindow` from `cg.location` flipped against the primary screen height.
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 900.0
        cg.location = CGPoint(x: windowPoint.x, y: primaryScreenHeight - windowPoint.y)
        let ev = try XCTUnwrap(NSEvent(cgEvent: cg))
        return ev
    }

    // MARK: - 1. Stationary-Cursor Scroll-Hover Parity (`CursorScroll`)

    @MainActor
    func testStationaryCursorScrollWheelUpdatesHoverDelegateTooltipAndCursor() throws {
        let doc = SheetDocument(doc: makeTallScrollableSheet())
        var cfg = CanvasHostConfiguration()
        cfg.animationsEnabled = false
        cfg.zoomWheel = false

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 260),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let canvasView = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 260),
            document: doc,
            configuration: cfg
        )
        window.contentView = canvasView
        canvasView.controller.updateViewportSize(CGSize(width: 480, height: 260))

        let spy = Wave52SpyDelegate()
        canvasView.delegate = spy

        // Pick a stationary pointer inside column 0 near the top-left of the sheet.
        let layout = canvasView.controller.currentLayout()
        guard layout.children.count > 20 else {
            XCTFail("Expected scrollable grid layout")
            return
        }
        let cell1Box = layout.children[2] // row 1, col 0
        let fixedTopLeftPt = canvasView.controller.presentedCamera.documentToScreen(
            CGPoint(x: cell1Box.x + 28.0, y: cell1Box.y + cell1Box.h * 0.5)
        )
        let fixedWindowPt = canvasView.windowPoint(fromTopLeftViewPoint: fixedTopLeftPt)

        // Initial mouseMoved over row 1 -> delegate receives row 1 hover selection.
        let initialMove = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .mouseMoved,
                location: fixedWindowPt,
                modifierFlags: [],
                timestamp: 1.0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 0,
                pressure: 0
            )
        )
        canvasView.mouseMoved(with: initialMove)
        let initialHover = try XCTUnwrap(spy.hoveredSelections.last ?? nil, "Expected initial hover selection")
        let initialRow = initialHover.y
        XCTAssertEqual(initialHover.x, 0)
        let initialNotificationCount = spy.hoveredSelections.count

        // Scroll downward so lower rows move beneath the SAME stationary pointer.
        let scrollDown = try makeScrollWheelEvent(
            deltaX: 0,
            deltaY: -120,
            windowPoint: fixedWindowPt
        )
        let scrollViewPt = canvasView.topLeftViewPoint(for: scrollDown)
        XCTAssertEqual(scrollViewPt.x, fixedTopLeftPt.x, accuracy: 1.0)
        XCTAssertEqual(scrollViewPt.y, fixedTopLeftPt.y, accuracy: 1.0)
        canvasView.scrollWheel(with: scrollDown)

        XCTAssertGreaterThan(
            spy.hoveredSelections.count,
            initialNotificationCount,
            "Stationary-cursor scrollWheel panning must notify canvas(_:didHoverSelection:) as cells scroll underneath"
        )
        let scrolledHover = try XCTUnwrap(spy.hoveredSelections.last ?? nil, "Expected updated hover selection after scroll")
        XCTAssertGreaterThan(
            scrolledHover.y,
            initialRow,
            "Scrolling down must move a lower row under the stationary pointer (was row \(initialRow), now row \(scrolledHover.y))"
        )
        XCTAssertEqual(
            canvasView.toolTip,
            canvasView.controller.tooltip(at: scrollViewPt),
            "Stationary-cursor scrollWheel panning must refresh cell tooltip"
        )

        // Scroll smoothly (unmodified pan) so row 10 ("https://treesheets.org/wave52") sits directly under the stationary pointer.
        let linkCellBox = layout.children[10 * 2]
        let cam = canvasView.controller.presentedCamera
        let currentDocPt = cam.screenToDocument(fixedTopLeftPt)
        let deltaScreenY = (currentDocPt.y - (linkCellBox.y + linkCellBox.h * 0.5)) * cam.zoom
        let scrollToLink = try makeScrollWheelEvent(
            deltaX: 0,
            deltaY: Int32(deltaScreenY.rounded()),
            windowPoint: fixedWindowPt
        )
        canvasView.scrollWheel(with: scrollToLink)
        let postLinkHover = try XCTUnwrap(spy.hoveredSelections.last ?? nil, "Expected hover over URL cell after scroll")
        XCTAssertEqual(postLinkHover.y, 10, "Row 10 URL cell must now be under the stationary pointer")
        let postLinkPt = canvasView.topLeftViewPoint(for: scrollToLink)
        let resolvedCursor = canvasView.controller.cursor(at: postLinkPt, modifiers: [.command], isSpacePressed: false)
        XCTAssertEqual(
            resolvedCursor,
            NSCursor.pointingHand,
            "Scrolling a URL cell under a stationary Cmd+pointer must resolve pointingHand cursor"
        )
    }

    // MARK: - 2. 5-Button Mouse Side Buttons & Horizontal Trackpad Swipe -> VIEWBACK / VIEWFORWARD

    @MainActor
    func testMouseSideButtonsAndHorizontalSwipeDispatchViewHistory() throws {
        let doc = SheetDocument(doc: try makeTwoLevelSheet())
        XCTAssertTrue(doc.zoom(1)) // [] -> [0], history back = [[]]

        var cfg = CanvasHostConfiguration()
        cfg.animationsEnabled = false

        let canvasView = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 320),
            document: doc,
            configuration: cfg
        )
        let spy = Wave52SpyDelegate()
        canvasView.delegate = spy

        let centerPt = NSPoint(x: 240, y: 160)
        let initialCamera = canvasView.controller.presentedCamera

        // Button 3 (Mouse Back side button) -> VIEWBACK, must NOT start middle-pan.
        let backDown = try makeOtherMouseEvent(type: .otherMouseDown, location: centerPt, buttonNumber: 3)
        let backDrag = try makeOtherMouseEvent(type: .otherMouseDragged, location: NSPoint(x: 180, y: 120), buttonNumber: 3)
        let backUp = try makeOtherMouseEvent(type: .otherMouseUp, location: NSPoint(x: 180, y: 120), buttonNumber: 3)
        canvasView.otherMouseDown(with: backDown)
        XCTAssertFalse(canvasView.controller.isPanning, "Button 3 must not start middle-mouse panning")
        canvasView.otherMouseDragged(with: backDrag)
        canvasView.otherMouseUp(with: backUp)
        XCTAssertEqual(canvasView.controller.presentedCamera, initialCamera, "Dragging button 3 must not pan camera")

        // Button 4 (Mouse Forward side button) -> VIEWFORWARD, must NOT start middle-pan.
        let fwdDown = try makeOtherMouseEvent(type: .otherMouseDown, location: centerPt, buttonNumber: 4)
        let fwdUp = try makeOtherMouseEvent(type: .otherMouseUp, location: centerPt, buttonNumber: 4)
        canvasView.otherMouseDown(with: fwdDown)
        XCTAssertFalse(canvasView.controller.isPanning, "Button 4 must not start middle-mouse panning")
        canvasView.otherMouseUp(with: fwdUp)

        XCTAssertEqual(spy.requestedCommands.count, 2)
        XCTAssertEqual(spy.requestedCommands[0].id, "VIEWBACK")
        XCTAssertEqual(spy.requestedCommands[0].recursive, false)
        XCTAssertEqual(spy.requestedCommands[1].id, "VIEWFORWARD")
        XCTAssertEqual(spy.requestedCommands[1].recursive, false)
        XCTAssertGreaterThanOrEqual(spy.activatedCount, 2)

        // Button 2 (Standard Middle Mouse Button) -> starts middle-pan, does NOT dispatch VIEWBACK/VIEWFORWARD.
        let midDown = try makeOtherMouseEvent(type: .otherMouseDown, location: centerPt, buttonNumber: 2)
        let midDrag = try makeOtherMouseEvent(type: .otherMouseDragged, location: NSPoint(x: 200, y: 140), buttonNumber: 2)
        let midUp = try makeOtherMouseEvent(type: .otherMouseUp, location: NSPoint(x: 200, y: 140), buttonNumber: 2)
        canvasView.otherMouseDown(with: midDown)
        XCTAssertTrue(canvasView.controller.isPanning, "Button 2 must preserve middle-mouse pan")
        canvasView.otherMouseDragged(with: midDrag)
        canvasView.otherMouseUp(with: midUp)
        XCTAssertFalse(canvasView.controller.isPanning, "Button 2 release must end middle-mouse pan")
        XCTAssertEqual(spy.requestedCommands.count, 2, "Middle mouse button must not dispatch view history commands")

        // Horizontal swipe helper: deltaX > 0 -> VIEWBACK, deltaX < 0 -> VIEWFORWARD, deltaX == 0 -> no-op.
        XCTAssertTrue(canvasView.handleHorizontalSwipe(deltaX: 1.0))
        XCTAssertTrue(canvasView.handleHorizontalSwipe(deltaX: -1.0))
        XCTAssertFalse(canvasView.handleHorizontalSwipe(deltaX: 0.0))
        XCTAssertEqual(spy.requestedCommands.map(\.id), ["VIEWBACK", "VIEWFORWARD", "VIEWBACK", "VIEWFORWARD"])

        // Standalone canvas mode (no delegate): side buttons & horizontal swipe navigate view history directly.
        canvasView.delegate = nil
        XCTAssertEqual(doc.doc.view, [0])
        canvasView.otherMouseDown(with: backDown)
        XCTAssertEqual(doc.doc.view, [], "Standalone button 3 must navigate back to []")
        canvasView.otherMouseDown(with: fwdDown)
        XCTAssertEqual(doc.doc.view, [0], "Standalone button 4 must navigate forward to [0]")
        XCTAssertTrue(canvasView.handleHorizontalSwipe(deltaX: 1.0))
        XCTAssertEqual(doc.doc.view, [], "Standalone horizontal swipe right (deltaX > 0) must navigate back to []")
        XCTAssertTrue(canvasView.handleHorizontalSwipe(deltaX: -1.0))
        XCTAssertEqual(doc.doc.view, [0], "Standalone horizontal swipe left (deltaX < 0) must navigate forward to [0]")
    }

    // MARK: - 3. Live Metal Shader Compile Validation & Zero-Crash Renderer Fallback

    @MainActor
    func testLiveMetalShaderValidationAndZeroCrashFallback() throws {
        TreeSheetsMetalShaders.clearCustomTransitionShaderValidationCache()
        defer { TreeSheetsMetalShaders.clearCustomTransitionShaderValidationCache() }

        // Confirm SpatialGatherTransitionPlugin stays #1 default transition plugin.
        XCTAssertEqual(HierarchyTransitionRegistry.shared.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        // 1. Built-in RadialIris & Starter Ripple shaders must validate cleanly (return nil).
        XCTAssertNil(
            TreeSheetsMetalShaders.validateCustomTransitionShader(
                source: RadialIrisTransitionPlugin.fragmentShaderMSL,
                entryPoint: "ts_radial_iris_transition_fragment"
            ),
            "Built-in RadialIris MSL must validate cleanly"
        )
        XCTAssertNil(
            TreeSheetsMetalShaders.validateCustomTransitionShader(
                source: HierarchyTransitionPluginLoader.starterRippleShaderMSL,
                entryPoint: HierarchyTransitionPluginLoader.starterRippleFragmentFunctionName
            ),
            "Starter Ripple MSL must validate cleanly"
        )

        // 2. Broken MSL syntax returns non-empty compiler diagnostic.
        let brokenMSL = """
        fragment float4 ts_broken_shader(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]]
        ) {
            float4 oops = undefined_identifier_xyz(1.0)
            return oops;
        }
        """
        let syntaxErr = TreeSheetsMetalShaders.validateCustomTransitionShader(
            source: brokenMSL,
            entryPoint: "ts_broken_shader"
        )
        XCTAssertNotNil(syntaxErr, "Broken MSL must return a compiler error diagnostic")
        XCTAssertFalse(syntaxErr?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        // 3. Valid MSL with wrong/missing entryPoint returns actionable diagnostic naming the missing function.
        let missingEntryErr = TreeSheetsMetalShaders.validateCustomTransitionShader(
            source: HierarchyTransitionPluginLoader.starterRippleShaderMSL,
            entryPoint: "ts_nonexistent_entry_point"
        )
        let unwrappedMissing = try XCTUnwrap(missingEntryErr, "Missing entryPoint must return an error")
        XCTAssertTrue(
            unwrappedMissing.contains("ts_nonexistent_entry_point"),
            "Missing entryPoint error should name the missing function: \(unwrappedMissing)"
        )

        // 4. Empty source / empty entryPoint rejected cleanly; nil device skips gracefully.
        XCTAssertNotNil(TreeSheetsMetalShaders.validateCustomTransitionShader(source: "   \n ", entryPoint: "fn"))
        XCTAssertNotNil(TreeSheetsMetalShaders.validateCustomTransitionShader(source: brokenMSL, entryPoint: "  "))
        XCTAssertNil(
            TreeSheetsMetalShaders.validateCustomTransitionShader(
                source: brokenMSL,
                entryPoint: "ts_broken_shader",
                device: nil
            ),
            "Missing MTLDevice in GPU-less environment must skip gracefully without false errors"
        )

        // 5. HierarchyTransitionPluginLoader surfaces compile diagnostics on broken `.metal` while keeping plugin registered,
        //    and auto-clears diagnostics once the `.metal` file is fixed!
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave52-shader-val-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pluginDir = tempDir.appendingPathComponent("broken-sample", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)
        let manifestURL = pluginDir.appendingPathComponent("manifest.tsplugin.json")
        let shaderURL = pluginDir.appendingPathComponent("broken.metal")
        let manifestJSON = """
        {
          "kind": "transition",
          "id": "wave52BrokenShader",
          "displayName": "Wave 52 Broken Shader",
          "duration": 0.30,
          "basePreset": "spatialGather",
          "shaderFile": "broken.metal",
          "fragmentFunction": "ts_broken_shader"
        }
        """
        try Data(manifestJSON.utf8).write(to: manifestURL)
        try Data(brokenMSL.utf8).write(to: shaderURL)

        let registry = HierarchyTransitionRegistry()
        let brokenReport = HierarchyTransitionPluginLoader.reload(from: tempDir, into: registry)
        XCTAssertEqual(brokenReport.loadedIDs, ["wave52BrokenShader"], "Plugin must remain registered for zero-crash fallback")
        XCTAssertNotNil(brokenReport.shaderErrorsByPluginID["wave52BrokenShader"])
        XCTAssertTrue(
            brokenReport.errors.contains { $0.contains("broken-sample/broken.metal") && $0.contains("Metal shader compile error") },
            "Diagnostics must include filename and Metal shader compile error, got: \(brokenReport.errors)"
        )

        // 6. Runtime zero-crash fallback: MetalCanvasView renders a mid-transition frame cleanly with broken shader plugin!
        let brokenPlugin = try XCTUnwrap(registry.plugin(for: "wave52BrokenShader") as? CustomMetalTransitionPlugin)
        let doc = SheetDocument(doc: try makeTwoLevelSheet())
        var cfg = CanvasHostConfiguration()
        cfg.animationsEnabled = true
        cfg.hierarchyTransitionPluginID = brokenPlugin.id
        let canvasView = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 320, height: 220),
            document: doc,
            configuration: cfg
        )
        let renderer = try XCTUnwrap(canvasView.renderer)
        if case .success = renderer.compileCustomTransitionPipeline(for: brokenPlugin) {
            XCTFail("Expected compileCustomTransitionPipeline to fail for broken MSL")
        }
        XCTAssertNotNil(renderer.lastCustomShaderError)

        // Register temporarily in shared registry, prime initial frame, trigger zoom transition, render mid-frame offscreen image -> zero crash!
        XCTAssertTrue(HierarchyTransitionRegistry.shared.registerUserPlugin(brokenPlugin, manifestURL: manifestURL))
        defer { HierarchyTransitionRegistry.shared.unregisterUserPlugins() }

        canvasView.controller.updateViewportSize(CGSize(width: 320, height: 220))
        _ = try canvasView.renderOffscreenImage()

        XCTAssertTrue(doc.zoom(1))
        canvasView.applyHostUpdate(document: doc, configuration: cfg, delegate: nil)
        let active = try XCTUnwrap(canvasView.controller.activeHierarchyTransition)
        _ = canvasView.controller.tickAnimation(at: active.startTime + active.duration * 0.4)
        let fallbackImage = try canvasView.renderOffscreenImage()
        XCTAssertGreaterThan(fallbackImage.width, 0)
        XCTAssertGreaterThan(fallbackImage.height, 0)

        // 7. Fix `.metal` file on disk -> reload clears shader error & diagnostics immediately!
        let validMSL = """
        fragment float4 ts_broken_shader(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]],
            texture2d<float> outgoingTex [[texture(0)]],
            texture2d<float> incomingTex [[texture(1)]]
        ) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
            float4 outLayer = sampleTransformedLayer(outgoingTex, s, in.viewPos, vp, u.outgoingTransform, 0.0);
            float4 inLayer = sampleTransformedLayer(incomingTex, s, in.viewPos, vp, u.incomingTransform, 0.0);
            float e = clamp(u.timing.y, 0.0, 1.0);
            float3 rgb = mix(outLayer.rgb, inLayer.rgb, e);
            return float4(rgb, 1.0);
        }
        """
        try Data(validMSL.utf8).write(to: shaderURL, options: .atomic)

        let fixedReport = HierarchyTransitionPluginLoader.reload(from: tempDir, into: registry)
        XCTAssertEqual(fixedReport.loadedIDs, ["wave52BrokenShader"])
        XCTAssertTrue(fixedReport.shaderErrorsByPluginID.isEmpty, "Fixing shader must clear shaderErrorsByPluginID: \(fixedReport.shaderErrorsByPluginID)")
        XCTAssertTrue(fixedReport.errors.isEmpty, "Fixing shader must clear diagnostics: \(fixedReport.errors)")
    }
}
