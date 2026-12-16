import AppKit
import CoreGraphics
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

final class Wave43TransitionSpeedAndStarterShaderTests: XCTestCase {

    // MARK: - Helpers

    private func makeNestedSheetDocument() -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = "Alpha"
        sheet.root.grid?.cells[0].background = 0xf0f6ff
        sheet.root.grid?.cells[1].text = "Ripple Hero"
        sheet.root.grid?.cells[1].background = 0xfff0d4

        var c0 = Cell(text: "Sub A"); c0.background = 0xd8f5e3
        var c1 = Cell(text: "Sub B"); c1.background = 0xffe3e3
        var c2 = Cell(text: "Sub C"); c2.background = 0xe3ecff
        var c3 = Cell(text: "Sub D"); c3.background = 0xf6e6ff
        var subGrid = try! Grid(cols: 2, rows: 2, cells: [c0, c1, c2, c3])
        subGrid.widths = [44, 44]
        sheet.root.grid?.cells[1].grid = subGrid
        sheet.root.grid?.cells[2].text = "Gamma"
        sheet.root.grid?.cells[3].text = "Delta"
        sheet.selection = GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1)
        return SheetDocument(doc: sheet)
    }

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

    // MARK: - 1. Transition Duration Scale Presets, Clamping & Proportional Landing Pulse

    @MainActor
    func testTransitionDurationScaleAndLandingPulseProportionalTiming() throws {
        // Verify preset math & clamping bounds (`0.4...2.5`)
        XCTAssertEqual(HierarchyTransitionSpeedPreset.fast.durationScale, 0.65, accuracy: 0.0001)
        XCTAssertEqual(HierarchyTransitionSpeedPreset.smooth.durationScale, 1.0, accuracy: 0.0001)
        XCTAssertEqual(HierarchyTransitionSpeedPreset.cinematic.durationScale, 1.45, accuracy: 0.0001)

        XCTAssertEqual(HierarchyTransitionSpeedPreset.clampDurationScale(0.05), 0.4, accuracy: 0.0001)
        XCTAssertEqual(HierarchyTransitionSpeedPreset.clampDurationScale(-3.0), 0.4, accuracy: 0.0001)
        XCTAssertEqual(HierarchyTransitionSpeedPreset.clampDurationScale(9.9), 2.5, accuracy: 0.0001)
        XCTAssertEqual(HierarchyTransitionSpeedPreset.clampDurationScale(.nan), 1.0, accuracy: 0.0001)
        XCTAssertEqual(HierarchyTransitionSpeedPreset.clampDurationScale(.infinity), 1.0, accuracy: 0.0001)

        XCTAssertEqual(HierarchyTransitionSpeedPreset.nearest(to: 0.65), .fast)
        XCTAssertEqual(HierarchyTransitionSpeedPreset.nearest(to: 1.0), .smooth)
        XCTAssertEqual(HierarchyTransitionSpeedPreset.nearest(to: 1.45), .cinematic)

        // Default `CanvasHostConfiguration` keeps `spatialGather` #1 and `1.0` scale
        let defaultCfg = CanvasHostConfiguration()
        XCTAssertEqual(defaultCfg.hierarchyTransitionPluginID, SpatialGatherTransitionPlugin.pluginID)
        XCTAssertEqual(defaultCfg.hierarchyTransitionDurationScale, 1.0, accuracy: 0.0001)

        // Verify Fast (0.65x), Smooth (1.0x), Cinematic (1.45x), and clamped extremes scale BOTH
        // `ActiveHierarchyTransition.duration` AND `landingPulse.startTime == startTime + duration * 0.72`
        let baseDuration = SpatialGatherTransitionPlugin().defaultDuration // 0.40s
        let testCases: [(requested: Double, expectedScale: Double)] = [
            (0.65, 0.65),
            (1.0, 1.0),
            (1.45, 1.45),
            (0.10, 0.4),   // clamped to min
            (10.0, 2.5)    // clamped to max
        ]

        let vp = CGSize(width: 640, height: 480)
        for tc in testCases {
            let doc = makeNestedSheetDocument()
            let cfg = CanvasHostConfiguration(
                hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
                hierarchyTransitionDurationScale: tc.requested,
                animationsEnabled: true
            )
            XCTAssertEqual(cfg.hierarchyTransitionDurationScale, tc.expectedScale, accuracy: 0.0001)

            let controller = CanvasInteractionController(document: doc, configuration: cfg, viewportSize: vp)
            // Start inside sub-level `[1]`, then zoom out to `[]` so `landingPulse` is created!
            XCTAssertTrue(doc.zoom(1))
            controller.syncDocumentAndConfiguration(document: doc, configuration: cfg)
            let deepScene = controller.buildRenderScene(caretVisible: false)

            XCTAssertTrue(doc.zoom(-1))
            controller.syncDocumentAndConfiguration(document: doc, configuration: cfg)
            let t0: CFTimeInterval = 100.0
            controller.startHierarchyTransition(
                fromView: [1],
                outgoingScene: deepScene,
                toView: [],
                now: t0
            )

            let active = try XCTUnwrap(controller.activeHierarchyTransition)
            let pulse = try XCTUnwrap(controller.landingPulse)
            let expectedDuration = baseDuration * tc.expectedScale

            XCTAssertEqual(active.pluginID, SpatialGatherTransitionPlugin.pluginID)
            XCTAssertEqual(active.direction, .zoomOut)
            XCTAssertEqual(active.duration, expectedDuration, accuracy: 0.0001)
            XCTAssertEqual(pulse.cellPath, [1])
            XCTAssertEqual(pulse.startTime, t0 + expectedDuration * 0.72, accuracy: 0.0001)
        }
    }

    // MARK: - 2. Starter `ripple.metal` Shader Real Apple Silicon Metal GPU Compilation & Rendering

    @MainActor
    func testStarterRippleMetalShaderCompilesAndRendersDistinctGPUPixels() throws {
        let renderer = try TreeSheetsMetalRenderer()
        let starterPlugin = CustomMetalTransitionPlugin(
            id: "starterRipple",
            displayName: "Starter Water Ripple",
            descriptionText: "Sample custom Metal shader transition creating concentric ripples from the focused cell.",
            defaultDuration: 0.38,
            fragmentShaderSource: HierarchyTransitionPluginLoader.starterRippleShaderMSL,
            fragmentFunctionName: HierarchyTransitionPluginLoader.starterRippleFragmentFunctionName,
            basePlugin: SpatialGatherTransitionPlugin()
        )

        // 1. Compiles cleanly on real Apple Silicon Metal GPU with 0 errors and caches PSO
        let res1 = renderer.compileCustomTransitionPipeline(for: starterPlugin)
        let res2 = renderer.compileCustomTransitionPipeline(for: starterPlugin)
        guard case .success(let pso1) = res1, case .success(let pso2) = res2 else {
            XCTFail("Starter ripple.metal failed Metal compilation: \(renderer.lastCustomShaderError ?? "unknown")")
            return
        }
        XCTAssertTrue(pso1 === pso2, "Compiled starter ripple pipeline must be cached across frames")
        XCTAssertNil(renderer.lastCustomShaderError)

        // 2. Render real GPU frames for overview, settled deep view, and mid-ripple transition
        let vp = CGSize(width: 640, height: 480)
        let doc = makeNestedSheetDocument()
        let cfg = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(origin: .zero, size: vp),
            document: doc,
            configuration: cfg,
            renderer: renderer
        )
        let overviewImg = try canvas.renderOffscreenImage()
        let overviewScene = canvas.controller.buildRenderScene(caretVisible: false)

        XCTAssertTrue(doc.zoom(1))
        canvas.applyHostUpdate(document: doc, configuration: cfg, delegate: nil)
        if let active = canvas.controller.activeHierarchyTransition {
            canvas.stepDisplayLink(at: active.startTime + active.duration + 0.05)
        }
        let deepImg = try canvas.renderOffscreenImage()
        let deepScene = canvas.controller.buildRenderScene(caretVisible: false)

        let midFrame = starterPlugin.evaluate(
            progress: 0.45,
            direction: .zoomIn,
            sourceRect: CGRect(x: 210, y: 70, width: 150, height: 75),
            targetRect: CGRect(x: 16, y: 16, width: 608, height: 448),
            viewportSize: vp
        )

        let rippleImg = try renderer.renderTransitionOffscreen(
            outgoingScene: overviewScene,
            incomingScene: deepScene,
            frame: midFrame,
            direction: .zoomIn,
            plugin: starterPlugin
        )
        let spatialImg = try renderer.renderTransitionOffscreen(
            outgoingScene: overviewScene,
            incomingScene: deepScene,
            frame: midFrame,
            direction: .zoomIn,
            plugin: SpatialGatherTransitionPlugin()
        )

        let hOverview = pixelChecksum(overviewImg)
        let hDeep = pixelChecksum(deepImg)
        let hRipple = pixelChecksum(rippleImg)
        let hSpatial = pixelChecksum(spatialImg)

        XCTAssertNotEqual(hOverview, hDeep)
        XCTAssertNotEqual(hRipple, hOverview, "Starter ripple mid-frame must differ from overview")
        XCTAssertNotEqual(hRipple, hDeep, "Starter ripple mid-frame must differ from deep scene")
        XCTAssertNotEqual(hRipple, hSpatial, "Starter ripple custom Metal shader must render distinct GPU pixels vs default SpatialGather shader")
    }

    // MARK: - 3. Nested Discovery & Cross-Kind `"theme"` Skipping in `HierarchyTransitionPluginLoader`

    func testNestedStarterDiscoveryAndThemeKindSkippingWithZeroErrors() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ts-wave43-loader-\(UUID().uuidString)", isDirectory: true)
        let pluginsDir = tempRoot.appendingPathComponent("plugins", isDirectory: true)
        let starterRippleDir = pluginsDir
            .appendingPathComponent("starter-examples", isDirectory: true)
            .appendingPathComponent("starter-ripple-transition", isDirectory: true)
        let starterThemeDir = pluginsDir
            .appendingPathComponent("starter-examples", isDirectory: true)
            .appendingPathComponent("starter-warm-theme", isDirectory: true)
        try fm.createDirectory(at: starterRippleDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: starterThemeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        try HierarchyTransitionPluginLoader.starterRippleShaderMSL.write(
            to: starterRippleDir.appendingPathComponent("ripple.metal"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {
          "kind": "transition",
          "id": "starterRipple",
          "displayName": "Starter Water Ripple",
          "duration": 0.38,
          "basePreset": "spatialGather",
          "shaderFile": "ripple.metal",
          "fragmentFunction": "\(HierarchyTransitionPluginLoader.starterRippleFragmentFunctionName)"
        }
        """.write(
            to: starterRippleDir.appendingPathComponent("manifest.tsplugin.json"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {
          "kind": "theme",
          "id": "starterSolarizedPaper",
          "displayName": "Starter Solarized Paper",
          "colors": {
            "cursorColor": "#1d4ed8"
          }
        }
        """.write(
            to: starterThemeDir.appendingPathComponent("manifest.tsplugin.json"),
            atomically: true,
            encoding: .utf8
        )

        let registry = HierarchyTransitionRegistry()
        let report = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)
        XCTAssertEqual(report.errors, [], "Transition loader must skip kind:theme cleanly with 0 errors")
        XCTAssertEqual(report.loadedIDs, ["starterRipple"])
        XCTAssertEqual(registry.allPlugins.first?.id, SpatialGatherTransitionPlugin.pluginID)
        XCTAssertNotNil(registry.plugin(for: "starterRipple").customFragmentShaderSource)
    }
}
