import AppKit
import CoreGraphics
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

final class Wave39TransitionChainingAndCustomShaderTests: XCTestCase {

    // MARK: - Helpers

    /// Builds a 3-level nested sheet:
    /// L0 (`[]`) -> L1 (`[1]`) -> L2 (`[1, 0]`) -> L3 (`[1, 0, 1]`).
    private func makeDeepNestedDocument() -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = "L0 Root A"
        sheet.root.grid?.cells[0].background = 0xf4f8ff
        sheet.root.grid?.cells[1].text = "L1 Branch"
        sheet.root.grid?.cells[1].background = 0xfff3d6
        sheet.root.grid?.cells[2].text = "L0 Root C"
        sheet.root.grid?.cells[3].text = "L0 Root D"

        var l3a = Cell(text: "L3 Leaf Alpha"); l3a.background = 0xe8f7ee
        var l3b = Cell(text: "L3 Leaf Beta"); l3b.background = 0xffeef0
        var l3Grid = try! Grid(cols: 2, rows: 1, cells: [l3a, l3b])
        l3Grid.widths = [40, 40]

        var l2a = Cell(text: "L2 Sibling"); l2a.background = 0xedf2ff
        var l2b = Cell(text: "L2 Deep Node"); l2b.background = 0xfdf2e9; l2b.grid = l3Grid
        var l2Grid = try! Grid(cols: 2, rows: 1, cells: [l2a, l2b])
        l2Grid.widths = [40, 40]

        var l1a = Cell(text: "L1 Subnode"); l1a.background = 0xdcf5e8; l1a.grid = l2Grid
        var l1b = Cell(text: "L1 Peer"); l1b.background = 0xe6f0ff
        var l1Grid = try! Grid(cols: 2, rows: 1, cells: [l1a, l1b])
        l1Grid.widths = [40, 40]

        sheet.root.grid?.cells[1].grid = l1Grid
        sheet.selection = GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1)
        return SheetDocument(doc: sheet)
    }

    private func pixelChecksum(_ image: CGImage) -> UInt64 {
        let pixels = extractRGBA(image)
        var hash: UInt64 = 14695981039346656037
        for b in pixels {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return hash
    }

    private func extractRGBA(_ image: CGImage) -> [UInt8] {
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
            return []
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return buf
    }

    private func averageLuminance(in image: CGImage, pixelRect: CGRect) -> Double {
        let pixels = extractRGBA(image)
        let w = image.width
        let h = image.height
        let minX = max(0, min(w - 1, Int(pixelRect.minX.rounded(.down))))
        let maxX = max(minX + 1, min(w, Int(pixelRect.maxX.rounded(.up))))
        let minY = max(0, min(h - 1, Int(pixelRect.minY.rounded(.down))))
        let maxY = max(minY + 1, min(h, Int(pixelRect.maxY.rounded(.up))))
        var total = 0.0
        var count = 0
        for y in minY..<maxY {
            let row = y * w * 4
            for x in minX..<maxX {
                let idx = row + x * 4
                let r = Double(pixels[idx]) / 255.0
                let g = Double(pixels[idx + 1]) / 255.0
                let b = Double(pixels[idx + 2]) / 255.0
                total += 0.2126 * r + 0.7152 * g + 0.0722 * b
                count += 1
            }
        }
        return total / Double(max(1, count))
    }

    // MARK: - 1. Rapid Multi-Step Hierarchy Transition Chaining (L0 -> L1 -> L2 -> L3 -> L2 -> L1 -> L0)

    @MainActor
    func testRapidMultiStepTransitionChainingMidFlightAndCleanIdleSettle() throws {
        let doc = makeDeepNestedDocument()
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: HeroZoomMorphTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            document: doc,
            configuration: config
        )

        // Prime initial frame at L0 (`[]`)
        _ = try canvas.renderOffscreenImage()
        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition)

        var seenTokens = Set<UUID>()

        // Step 1: L0 ([]) -> L1 ([1])
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [1])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        let t1 = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "L0 -> L1 must start transition")
        XCTAssertEqual(t1.fromView, [])
        XCTAssertEqual(t1.toView, [1])
        XCTAssertEqual(t1.direction, .zoomIn)
        XCTAssertTrue(seenTokens.insert(t1.token).inserted)

        // Advance only 35% into transition (mid-flight!) and render a live mid-flight frame
        canvas.stepDisplayLink(at: t1.startTime + t1.duration * 0.35)
        XCTAssertTrue(canvas.controller.isAnimatingHierarchyTransition)
        let mid1Img = try canvas.renderOffscreenImage()

        // Step 2 (MID-FLIGHT): select [1, 0] and dive L1 ([1]) -> L2 ([1, 0]) before L0 -> L1 finishes!
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [1, 0])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        let t2 = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Mid-flight L1 -> L2 must chain cleanly without dropping")
        XCTAssertEqual(t2.fromView, [1])
        XCTAssertEqual(t2.toView, [1, 0])
        XCTAssertEqual(t2.direction, .zoomIn)
        XCTAssertTrue(seenTokens.insert(t2.token).inserted, "Chained transition must allocate a fresh UUID token")

        // Step 3 (IMMEDIATE BACK-TO-BACK MID-FLIGHT, even without an intervening render!): L2 ([1, 0]) -> L3 ([1, 0, 1])
        doc.choose(GridSelection(grid: [1, 0], x: 1, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [1, 0, 1])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        let t3 = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Back-to-back mid-flight L2 -> L3 must chain cleanly")
        XCTAssertEqual(t3.fromView, [1, 0])
        XCTAssertEqual(t3.toView, [1, 0, 1])
        XCTAssertEqual(t3.direction, .zoomIn)
        XCTAssertTrue(seenTokens.insert(t3.token).inserted)

        canvas.stepDisplayLink(at: t3.startTime + t3.duration * 0.40)
        let mid3Img = try canvas.renderOffscreenImage()
        XCTAssertNotEqual(pixelChecksum(mid1Img), pixelChecksum(mid3Img), "Chained GPU transition frames must render fresh outgoing/incoming levels")

        // Step 4 (RAPID BACK-OUT MID-FLIGHT): L3 ([1, 0, 1]) -> L2 ([1, 0])
        XCTAssertTrue(doc.zoom(-1))
        XCTAssertEqual(doc.doc.view, [1, 0])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        let t4 = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Mid-flight back-out L3 -> L2 must animate")
        XCTAssertEqual(t4.fromView, [1, 0, 1])
        XCTAssertEqual(t4.toView, [1, 0])
        XCTAssertEqual(t4.direction, .zoomOut)
        XCTAssertTrue(seenTokens.insert(t4.token).inserted)
        canvas.stepDisplayLink(at: t4.startTime + t4.duration * 0.30)
        _ = try canvas.renderOffscreenImage()

        // Step 5 (RAPID BACK-OUT MID-FLIGHT): L2 ([1, 0]) -> L1 ([1])
        XCTAssertTrue(doc.zoom(-1))
        XCTAssertEqual(doc.doc.view, [1])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        let t5 = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Mid-flight back-out L2 -> L1 must animate")
        XCTAssertEqual(t5.fromView, [1, 0])
        XCTAssertEqual(t5.toView, [1])
        XCTAssertEqual(t5.direction, .zoomOut)
        XCTAssertTrue(seenTokens.insert(t5.token).inserted)
        canvas.stepDisplayLink(at: t5.startTime + t5.duration * 0.30)
        _ = try canvas.renderOffscreenImage()

        // Step 6 (RAPID BACK-OUT MID-FLIGHT): L1 ([1]) -> L0 ([])
        XCTAssertTrue(doc.zoom(-1))
        XCTAssertEqual(doc.doc.view, [])
        canvas.applyHostUpdate(document: doc, configuration: config, delegate: nil)
        let t6 = try XCTUnwrap(canvas.controller.activeHierarchyTransition, "Mid-flight back-out L1 -> L0 must animate")
        XCTAssertEqual(t6.fromView, [1])
        XCTAssertEqual(t6.toView, [])
        XCTAssertEqual(t6.direction, .zoomOut)
        XCTAssertTrue(seenTokens.insert(t6.token).inserted)
        XCTAssertNil(canvas.controller.landingPulse, "Highlight 3 disables the blinking blue landingPulse overlay on Zoom Out")
        XCTAssertEqual(seenTokens.count, 6, "All 6 rapid chained transitions must have unique UUID tokens")

        // Tick past transition + landing pulse completion and verify zero double-trigger & 0% idle!
        canvas.stepDisplayLink(at: t6.startTime + t6.duration + 0.05)
        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition)
        _ = try canvas.renderOffscreenImage()
        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition, "Post-transition buildRenderScene must never double-trigger")

        canvas.stepDisplayLink(at: t6.startTime + t6.duration + 1.0)
        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition)
        XCTAssertFalse(canvas.controller.isAnimatingLandingPulse)
        XCTAssertFalse(canvas.controller.isAnimatingCamera)
        XCTAssertFalse(canvas.isDisplayLinkActive, "DisplayLink must pause cleanly to 0% idle after chained transitions settle")
    }

    @MainActor
    func testRapidZoomStepsAndDirectBuildRenderSceneChainingMidFlight() throws {
        let doc = makeDeepNestedDocument()
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: HeroZoomMorphTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let controller = CanvasInteractionController(
            document: doc,
            configuration: config,
            viewportSize: CGSize(width: 640, height: 480),
            contentsScale: 2.0
        )

        _ = controller.buildRenderScene(caretVisible: false)

        // Rapid wheel/keyboard `zoomSteps` dive L0 -> L1
        XCTAssertTrue(controller.zoomSteps(at: CGPoint(x: 220, y: 120), steps: 1, animated: true))
        let z1 = try XCTUnwrap(controller.activeHierarchyTransition)
        XCTAssertEqual(z1.fromView, [])
        XCTAssertEqual(z1.toView, [1])
        XCTAssertEqual(z1.direction, .zoomIn)

        // Mid-flight at 30%: trigger another `zoomSteps` L1 -> L2
        XCTAssertTrue(controller.tickAnimation(at: z1.startTime + z1.duration * 0.30))
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(controller.zoomSteps(at: CGPoint(x: 120, y: 100), steps: 1, animated: true))
        let z2 = try XCTUnwrap(controller.activeHierarchyTransition)
        XCTAssertEqual(z2.fromView, [1])
        XCTAssertEqual(z2.toView, [1, 0])
        XCTAssertEqual(z2.direction, .zoomIn)
        XCTAssertNotEqual(z1.token, z2.token)

        // Mid-flight at 30%: direct `doc.zoom(-1)` + `buildRenderScene` (standalone canvas path)
        XCTAssertTrue(controller.tickAnimation(at: z2.startTime + z2.duration * 0.30))
        _ = controller.buildRenderScene(caretVisible: false)
        XCTAssertTrue(doc.zoom(-1))
        _ = controller.buildRenderScene(caretVisible: false)
        let z3 = try XCTUnwrap(controller.activeHierarchyTransition)
        XCTAssertEqual(z3.fromView, [1, 0])
        XCTAssertEqual(z3.toView, [1])
        XCTAssertEqual(z3.direction, .zoomOut)
        XCTAssertNotEqual(z2.token, z3.token)

        // Calling `buildRenderScene` again on the same frame must NOT double-trigger a new token!
        _ = controller.buildRenderScene(caretVisible: false)
        XCTAssertEqual(controller.activeHierarchyTransition?.token, z3.token)

        // Settle cleanly to 0% idle
        XCTAssertTrue(controller.tickAnimation(at: z3.startTime + z3.duration + 0.05))
        XCTAssertFalse(controller.isAnimatingHierarchyTransition)
        XCTAssertFalse(controller.tickAnimation(at: z3.startTime + z3.duration + 1.0))
        XCTAssertFalse(controller.isAnimatingLandingPulse)
        XCTAssertFalse(controller.isAnimatingCamera)
    }

    // MARK: - 2. Valid Runtime-Compiled Custom `.metal` Transition Shader Plugin

    @MainActor
    func testValidCustomMetalFragmentShaderPluginCompilesAndProducesDistinctGPUPixels() throws {
        let renderer = try TreeSheetsMetalRenderer()
        let doc = makeDeepNestedDocument()
        let config = CanvasHostConfiguration(
            hierarchyTransitionPluginID: HeroZoomMorphTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let controller = CanvasInteractionController(
            document: doc,
            configuration: config,
            viewportSize: CGSize(width: 480, height: 320),
            contentsScale: 2.0
        )

        let outScene = controller.buildRenderScene(caretVisible: false)
        XCTAssertTrue(doc.zoom(1))
        controller.syncDocumentAndConfiguration(document: doc, configuration: config)
        controller.cancelHierarchyTransition()
        let inScene = controller.buildRenderScene(caretVisible: false)

        // Prelude-assisted custom MSL radial wipe + chromatic spotlight shader
        let radialWipeMSL = """
        fragment float4 ts_custom_transition_fragment(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]],
            texture2d<float> outgoingTex [[texture(0)]],
            texture2d<float> incomingTex [[texture(1)]]
        ) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
            float2 uv = clamp(in.viewPos / vp, float2(0.0), float2(1.0));
            float2 center = float2(0.5, 0.5);
            float dist = length(uv - center);
            float radius = mix(0.05, 0.90, clamp(u.timing.y, 0.0, 1.0));
            float mask = 1.0 - smoothstep(radius - 0.04, radius + 0.04, dist);

            float4 outCol = outgoingTex.sample(s, uv);
            float4 inCol = incomingTex.sample(s, uv);
            // Chromatic spotlight tint along the radial wipe frontier
            float ring = exp(-pow((dist - radius) * 28.0, 2.0));
            float3 spotlight = float3(0.95, 0.35, 0.15) * ring * 0.75;
            float3 rgb = mix(outCol.rgb * 0.65, inCol.rgb, mask) + spotlight;
            return float4(clamp(rgb, 0.0, 1.0), 1.0);
        }
        """

        let customPlugin = CustomMetalTransitionPlugin(
            id: "wave39.radialSpotlight",
            displayName: "Radial Spotlight",
            fragmentShaderSource: radialWipeMSL
        )

        // Compile & verify pipeline caching
        let firstCompile = renderer.compileCustomTransitionPipeline(for: customPlugin)
        let secondCompile = renderer.compileCustomTransitionPipeline(for: customPlugin)
        guard case .success(let pso1) = firstCompile,
              case .success(let pso2) = secondCompile else {
            XCTFail("Valid custom MSL transition plugin failed to compile: \(renderer.lastCustomShaderError ?? "unknown")")
            return
        }
        XCTAssertTrue(pso1 === pso2, "Compiled custom Metal pipeline must be cached across 120Hz frames")

        // Render identical transition frame through built-in vs custom Metal shader and compare GPU output
        let frame = customPlugin.evaluate(
            progress: 0.45,
            direction: .zoomIn,
            sourceRect: CGRect(x: 200, y: 40, width: 120, height: 60),
            targetRect: CGRect(x: 10, y: 10, width: 460, height: 300),
            viewportSize: CGSize(width: 480, height: 320)
        )

        let defaultImg = try renderer.renderTransitionOffscreen(
            outgoingScene: outScene,
            incomingScene: inScene,
            frame: frame,
            direction: .zoomIn,
            plugin: HeroZoomMorphTransitionPlugin()
        )
        let customImg = try renderer.renderTransitionOffscreen(
            outgoingScene: outScene,
            incomingScene: inScene,
            frame: frame,
            direction: .zoomIn,
            plugin: customPlugin
        )

        XCTAssertEqual(defaultImg.width, customImg.width)
        XCTAssertEqual(defaultImg.height, customImg.height)
        XCTAssertNotEqual(
            pixelChecksum(defaultImg),
            pixelChecksum(customImg),
            "Custom runtime-compiled MSL fragment shader must produce distinct GPU output vs default pipeline"
        )

        // Also test standalone MSL (explicit `#include <metal_stdlib>`) registered in HierarchyTransitionRegistry via MetalCanvasView!
        let standaloneMSL = """
        #include <metal_stdlib>
        using namespace metal;
        struct TransitionCompositeUniforms {
            float4 viewportAndFlags;
            float4 outgoingTransform;
            float4 incomingTransform;
            float4 focusRingRect;
            float4 focusRingStyle;
            float4 focusRingColor;
            float4 backdropColor;
            float4 timing;
        };
        struct TransitionVaryings {
            float4 position [[position]];
            float2 viewPos;
        };
        fragment float4 custom_wipe_entry(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]],
            texture2d<float> outgoingTex [[texture(0)]],
            texture2d<float> incomingTex [[texture(1)]]
        ) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float2 uv = clamp(in.viewPos / max(float2(1.0), u.viewportAndFlags.xy), float2(0.0), float2(1.0));
            float split = clamp(u.timing.x, 0.0, 1.0);
            float4 col = (uv.x < split) ? incomingTex.sample(s, uv) : outgoingTex.sample(s, uv);
            return float4(col.rgb * float3(0.85, 0.95, 1.0), 1.0);
        }
        """
        let standalonePlugin = CustomMetalTransitionPlugin(
            id: "wave39.standaloneSplitWipe",
            displayName: "Standalone Split Wipe",
            fragmentShaderSource: standaloneMSL,
            fragmentFunctionName: "custom_wipe_entry"
        )
        HierarchyTransitionRegistry.shared.register(standalonePlugin)
        defer { HierarchyTransitionRegistry.shared.unregister(id: standalonePlugin.id) }

        let canvasDoc = makeDeepNestedDocument()
        let customCfg = CanvasHostConfiguration(
            hierarchyTransitionPluginID: standalonePlugin.id,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 320),
            document: canvasDoc,
            configuration: customCfg,
            renderer: renderer
        )
        _ = try canvas.renderOffscreenImage()
        XCTAssertTrue(canvasDoc.zoom(1))
        canvas.applyHostUpdate(document: canvasDoc, configuration: customCfg, delegate: nil)
        let trans = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        canvas.stepDisplayLink(at: trans.startTime + trans.duration * 0.5)
        let canvasCustomImg = try canvas.renderOffscreenImage()
        XCTAssertEqual(canvasCustomImg.width, Int(480 * canvas.layer!.contentsScale))
        XCTAssertNotEqual(pixelChecksum(canvasCustomImg), pixelChecksum(defaultImg))
    }

    // MARK: - 3. Malformed Custom `.metal` Shader Plugin Graceful Fallback

    @MainActor
    func testInvalidCustomMetalShaderFallsBackGracefullyWithZeroCrash() throws {
        let renderer = try TreeSheetsMetalRenderer()
        let doc = makeDeepNestedDocument()
        let config = CanvasHostConfiguration(animationsEnabled: true)
        let controller = CanvasInteractionController(
            document: doc,
            configuration: config,
            viewportSize: CGSize(width: 400, height: 300),
            contentsScale: 2.0
        )

        let outScene = controller.buildRenderScene(caretVisible: false)
        XCTAssertTrue(doc.zoom(1))
        controller.syncDocumentAndConfiguration(document: doc, configuration: config)
        controller.cancelHierarchyTransition()
        let inScene = controller.buildRenderScene(caretVisible: false)

        let brokenSyntaxPlugin = CustomMetalTransitionPlugin(
            id: "wave39.brokenSyntax",
            displayName: "Broken Syntax",
            fragmentShaderSource: "fragment float4 ts_custom_transition_fragment( INVALID SYNTAX @@@ { return nope; }"
        )
        let missingEntryPlugin = CustomMetalTransitionPlugin(
            id: "wave39.missingEntry",
            displayName: "Missing Entry",
            fragmentShaderSource: "fragment float4 some_other_name() { return float4(1.0); }",
            fragmentFunctionName: "ts_custom_transition_fragment"
        )

        if case .success = renderer.compileCustomTransitionPipeline(for: brokenSyntaxPlugin) {
            XCTFail("Broken MSL syntax must fail compilation")
        }
        XCTAssertNotNil(renderer.lastCustomShaderError, "Failed MSL compilation must populate lastCustomShaderError")

        if case .success = renderer.compileCustomTransitionPipeline(for: missingEntryPlugin) {
            XCTFail("Missing entry point must fail compilation")
        }
        XCTAssertTrue(renderer.lastCustomShaderError?.contains("ts_custom_transition_fragment") == true)

        let frame = HeroZoomMorphTransitionPlugin().evaluate(
            progress: 0.5,
            direction: .zoomIn,
            sourceRect: CGRect(x: 160, y: 40, width: 100, height: 50),
            targetRect: CGRect(x: 10, y: 10, width: 380, height: 280),
            viewportSize: CGSize(width: 400, height: 300)
        )

        let expectedFallbackImg = try renderer.renderTransitionOffscreen(
            outgoingScene: outScene,
            incomingScene: inScene,
            frame: frame,
            direction: .zoomIn,
            plugin: nil
        )
        let brokenRenderedImg = try renderer.renderTransitionOffscreen(
            outgoingScene: outScene,
            incomingScene: inScene,
            frame: frame,
            direction: .zoomIn,
            plugin: brokenSyntaxPlugin
        )
        let missingEntryRenderedImg = try renderer.renderTransitionOffscreen(
            outgoingScene: outScene,
            incomingScene: inScene,
            frame: frame,
            direction: .zoomIn,
            plugin: missingEntryPlugin
        )

        XCTAssertEqual(
            pixelChecksum(brokenRenderedImg),
            pixelChecksum(expectedFallbackImg),
            "Malformed custom MSL shader must fall back pixel-identically to built-in transitionPipeline with zero crash"
        )
        XCTAssertEqual(
            pixelChecksum(missingEntryRenderedImg),
            pixelChecksum(expectedFallbackImg),
            "Missing custom MSL entry point must fall back pixel-identically to built-in transitionPipeline with zero crash"
        )
    }

    // MARK: - 4. C++ `A_HOVERSHADOW`, `A_CENTERED` & `A_SHRINKTEXT` Live Canvas Synchronization

    @MainActor
    func testHoverShadowOffClearsHoverImmediatelyAndCenteredShrinkSyncLive() {
        let doc = makeDeepNestedDocument()
        var opts = ViewOptions()
        opts.hoverShadow = true
        opts.centered = false
        opts.shrink = true
        var config = CanvasHostConfiguration(viewOptions: opts)

        let controller = CanvasInteractionController(
            document: doc,
            configuration: config,
            viewportSize: CGSize(width: 800, height: 600),
            contentsScale: 2.0
        )

        // Hover over cell [0]
        let initialLayout = controller.currentLayout()
        let box0 = TreeSheetsLayout.box(for: [0], in: initialLayout)!
        let screenCenter0 = controller.presentedCamera.documentToScreen(CGPoint(x: box0.frame.midX, y: box0.frame.midY))
        XCTAssertTrue(controller.updateHover(at: screenCenter0))
        XCTAssertEqual(controller.hoveredPath, [0])
        XCTAssertNotNil(controller.hoveredSelection)

        // Toggle `hoverShadow` true -> false: must clear hover state IMMEDIATELY without moving mouse (`tsframe.h:1837-1845`)
        config.viewOptions.hoverShadow = false
        controller.syncDocumentAndConfiguration(document: doc, configuration: config)
        XCTAssertNil(controller.hoveredPath, "Disabling hoverShadow must immediately clear hoveredPath")
        XCTAssertNil(controller.hoveredSelection, "Disabling hoverShadow must immediately clear hoveredSelection")
        XCTAssertNil(controller.hoverFoldIconRect)
        XCTAssertNil(controller.hoverCheckRect)
        XCTAssertNil(controller.hoverNoteRect)

        // Toggle `centered`: resets overscroll and updates target camera origin (`tsframe.h:1848-1856`)
        let uncenteredPanX = controller.targetCamera.panX
        config.viewOptions.centered = true
        controller.syncDocumentAndConfiguration(document: doc, configuration: config)
        XCTAssertEqual(controller.overscrollOffset, .zero)
        XCTAssertGreaterThan(controller.targetCamera.panX, uncenteredPanX, "Enabling centered must shift small sheet toward viewport center")

        // Toggle `shrink`: immediately invalidates LayoutCacheKey and updates deep cell font size (`tsframe.h:1857-1866`)
        let layoutCountBefore = controller.layoutComputationCount
        let deepBoxShrunk = TreeSheetsLayout.box(for: [1, 0], in: controller.currentLayout())!
        config.viewOptions.shrink = false
        controller.syncDocumentAndConfiguration(document: doc, configuration: config)
        let deepBoxUnshrunk = TreeSheetsLayout.box(for: [1, 0], in: controller.currentLayout())!
        XCTAssertGreaterThan(controller.layoutComputationCount, layoutCountBefore, "Toggling shrink must invalidate layout cache immediately")
        XCTAssertGreaterThan(deepBoxUnshrunk.fontSize, deepBoxShrunk.fontSize, "Disabling shrink must increase nested cell font size")
    }

    // MARK: - 5. Original C++ `sys->darkennonmatchingcells` Live Search Darkening (`cell.h:181-184`)

    @MainActor
    func testSearchDarkeningDimsNonMatchingCellsAndPreservesMatchingTagAndBlobLineParity() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.background = 0xffffff
        sheet.tags = [TagEntry(name: "Urgent", background: 0xffd0d0, foreground: 0x200000)]

        // Cell [0]: matches search -> stays bright 0xffffff
        sheet.root.grid?.cells[0].text = "Alpha Target"
        sheet.root.grid?.cells[0].background = 0xffffff

        // Cell [1]: does NOT match search -> dimmed by 800/1000 (`0xcccccc`)
        sheet.root.grid?.cells[1].text = "Beta Other"
        sheet.root.grid?.cells[1].background = 0xffffff

        // Cell [2]: Tag cell, does NOT match search -> tag bg `0xffd0d0` dimmed by 0.8 (`cell.h:171, 181-184`)
        sheet.root.grid?.cells[2].text = "Urgent"
        sheet.root.grid?.cells[2].background = 0xffffff

        // Cell [3]: DS_BLOBLINE (`draw == 2`) container with child matching & non-matching (`cell.h:173-188`)
        var blobChild = Cell(text: "Alpha Nested")
        blobChild.background = 0xffffff
        var blobGrid = try! Grid(cols: 1, rows: 1, cells: [blobChild])
        blobGrid.widths = [40]
        sheet.root.grid?.cells[3].text = "LineParent"
        sheet.root.grid?.cells[3].draw = 2
        sheet.root.grid?.cells[3].background = 0xffffff
        sheet.root.grid?.cells[3].grid = blobGrid

        // A. Active search with `darken = true`
        var searchOpts = ViewOptions()
        searchOpts.search = "Alpha"
        searchOpts.darken = true
        searchOpts.caseSensitive = true

        let darkLayout = TreeSheetsLayout.layout(sheet: sheet, options: searchOpts)
        let matchBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: darkLayout))
        let nonMatchBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: darkLayout))
        let tagNonMatchBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: darkLayout))
        let blobLineBox = try XCTUnwrap(TreeSheetsLayout.box(for: [3], in: darkLayout))
        let blobChildBox = try XCTUnwrap(TreeSheetsLayout.box(for: [3, 0], in: darkLayout))

        XCTAssertTrue(matchBox.found)
        XCTAssertEqual(matchBox.bg, 0xffffff, "Matching cell must remain bright")
        XCTAssertFalse(nonMatchBox.found)
        XCTAssertEqual(nonMatchBox.bg, TreeSheetsColor.dimmed(0xffffff, factor: 0.8), "Non-matching cell must be dimmed to 800/1000")
        XCTAssertEqual(tagNonMatchBox.bg, TreeSheetsColor.dimmed(0xffd0d0, factor: 0.8), "Non-matching tag cell must dim its tag background by 0.8")
        XCTAssertEqual(
            blobChildBox.parentBg,
            blobLineBox.parentBg,
            "DS_BLOBLINE child must inherit parentBg skipping the blobline container (cell.h:175-178)"
        )
        XCTAssertEqual(blobChildBox.bg, 0xffffff, "Matching DS_BLOBLINE child must stay bright")

        // Verify actual Metal GPU offscreen pixels: matching cell is brighter than non-matching cell!
        let renderer = try TreeSheetsMetalRenderer()
        let scale: CGFloat = 2.0
        let vp = CGSize(width: 500, height: 300)
        var renderSheet = sheet
        renderSheet.selection = nil // avoid selection overlay tinting our background pixel measurement
        let darkScene = CanvasRenderScene(
            sheet: renderSheet,
            layoutRoot: darkLayout,
            options: searchOpts,
            viewportSize: vp,
            contentsScale: scale
        )
        let darkImg = try renderer.renderOffscreen(scene: darkScene)

        // Sample right-side margin inside each cell (pure background fill, clear of text glyphs)
        func bgSampleRect(_ box: LayoutBox) -> CGRect {
            CGRect(
                x: (box.x + box.w - 6.0) * scale,
                y: (box.y + 3.0) * scale,
                width: 4.0 * scale,
                height: max(4.0, box.h - 6.0) * scale
            )
        }
        let matchLum = averageLuminance(in: darkImg, pixelRect: bgSampleRect(matchBox))
        let nonMatchLum = averageLuminance(in: darkImg, pixelRect: bgSampleRect(nonMatchBox))
        XCTAssertGreaterThan(matchLum, 0.95, "Matching cell GPU background must stay bright white")
        XCTAssertLessThan(nonMatchLum, 0.86, "Non-matching cell GPU background must be darkened to ~0.8x luminance")
        XCTAssertGreaterThan(matchLum - nonMatchLum, 0.14)

        // B. Clearing search (`search = ""`, `darken = false`) restores full bright backgrounds
        searchOpts.search = ""
        searchOpts.darken = false
        let clearLayout = TreeSheetsLayout.layout(sheet: renderSheet, options: searchOpts)
        let clearNonMatchBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: clearLayout))
        XCTAssertEqual(clearNonMatchBox.bg, 0xffffff)
        let clearScene = CanvasRenderScene(
            sheet: renderSheet,
            layoutRoot: clearLayout,
            options: searchOpts,
            viewportSize: vp,
            contentsScale: scale
        )
        let clearImg = try renderer.renderOffscreen(scene: clearScene)
        let clearedLum = averageLuminance(in: clearImg, pixelRect: bgSampleRect(clearNonMatchBox))
        XCTAssertGreaterThan(clearedLum, 0.95, "Clearing search must restore non-matching cell GPU luminance to bright white")
    }
}
