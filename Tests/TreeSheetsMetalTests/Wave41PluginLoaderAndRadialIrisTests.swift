import AppKit
import CoreGraphics
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

final class Wave41PluginLoaderAndRadialIrisTests: XCTestCase {

    // MARK: - Helpers

    private func makeNestedSheetDocument() -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = "Alpha"
        sheet.root.grid?.cells[0].background = 0xf0f6ff
        sheet.root.grid?.cells[1].text = "Iris Hero"
        sheet.root.grid?.cells[1].background = 0xfff0d4

        var c0 = Cell(text: "Sub A"); c0.background = 0xd8f5e3
        var c1 = Cell(text: "Sub B"); c1.background = 0xffe3e3
        var c2 = Cell(text: "Sub C"); c2.background = 0xe3ecff
        var c3 = Cell(text: "Sub D"); c3.background = 0xf6e6ff
        var subGrid = try! Grid(cols: 2, rows: 2, cells: [c0, c1, c2, c3])
        subGrid.widths = [42, 42]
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

    private static let sampleCustomShaderMSL = """
    fragment float4 ts_custom_transition_fragment(
        TransitionVaryings in [[stage_in]],
        constant TransitionCompositeUniforms &u [[buffer(0)]],
        texture2d<float> outgoingTex [[texture(0)]],
        texture2d<float> incomingTex [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
        float2 uv = clamp(in.viewPos / vp, float2(0.0), float2(1.0));
        float split = clamp(u.timing.y, 0.0, 1.0);
        float4 a = outgoingTex.sample(s, uv);
        float4 b = incomingTex.sample(s, uv);
        float mask = smoothstep(split - 0.06, split + 0.06, uv.x);
        float3 col = mix(b.rgb * float3(1.0, 0.94, 0.88), a.rgb * float3(0.88, 0.94, 1.0), mask);
        return float4(col, 1.0);
    }
    """

    // MARK: - 1. Drop-In Plugin Discovery, Hot-Reload & Unload

    @MainActor
    func testDropInPluginDiscoveryHotReloadAndUnload() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ts-wave41-plugins-\(UUID().uuidString)", isDirectory: true)
        let pluginsDir = tempRoot.appendingPathComponent("plugins", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let registry = HierarchyTransitionRegistry()

        // Non-existent plugins directory is a graceful no-op
        let emptyReport = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)
        XCTAssertEqual(emptyReport.loadedIDs, [])
        XCTAssertEqual(emptyReport.errors, [])
        XCTAssertEqual(registry.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

        // 1. Top-level `*.tsplugin.json` + `.metal`
        try Self.sampleCustomShaderMSL.write(
            to: pluginsDir.appendingPathComponent("my_shader.metal"),
            atomically: true,
            encoding: .utf8
        )
        let topManifest = """
        {
          "id": "myRadialZoom",
          "displayName": "My Radial Zoom",
          "description": "Custom radial spotlight transition",
          "duration": 0.36,
          "basePreset": "spatialGather",
          "shaderFile": "my_shader.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """
        let topManifestURL = pluginsDir.appendingPathComponent("my_radial_zoom.tsplugin.json")
        try topManifest.write(to: topManifestURL, atomically: true, encoding: .utf8)

        // 2. Subfolder `<plugins>/<sub1>/manifest.tsplugin.json`
        let sub1 = pluginsDir.appendingPathComponent("sub-one", isDirectory: true)
        try fm.createDirectory(at: sub1, withIntermediateDirectories: true)
        try Self.sampleCustomShaderMSL.write(
            to: sub1.appendingPathComponent("sub1.metal"),
            atomically: true,
            encoding: .utf8
        )
        let sub1Manifest = """
        {
          "id": "subOneSlide",
          "displayName": "Sub One Slide",
          "duration": 0.29,
          "basePreset": "heroZoom",
          "shaderFile": "sub1.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """
        try sub1Manifest.write(
            to: sub1.appendingPathComponent("manifest.tsplugin.json"),
            atomically: true,
            encoding: .utf8
        )

        // 3. Subfolder `<plugins>/<sub2>/plugin.json`
        let sub2 = pluginsDir.appendingPathComponent("sub-two", isDirectory: true)
        try fm.createDirectory(at: sub2, withIntermediateDirectories: true)
        let sub2Manifest = """
        {
          "id": "subTwoPreset",
          "displayName": "Sub Two Preset",
          "duration": 0.42,
          "basePreset": "radialIris"
        }
        """
        try sub2Manifest.write(
            to: sub2.appendingPathComponent("plugin.json"),
            atomically: true,
            encoding: .utf8
        )

        let report1 = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)
        XCTAssertEqual(report1.errors, [])
        XCTAssertEqual(Set(report1.loadedIDs), Set(["myRadialZoom", "subOneSlide", "subTwoPreset"]))
        XCTAssertEqual(registry.loadedUserPluginIDs.count, 3)
        XCTAssertEqual(registry.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID, "spatialGather must remain #1 default")

        let loadedRadial = registry.plugin(for: "myRadialZoom")
        XCTAssertEqual(loadedRadial.displayName, "My Radial Zoom")
        XCTAssertEqual(loadedRadial.defaultDuration, 0.36, accuracy: 0.001)
        XCTAssertNotNil(loadedRadial.customFragmentShaderSource)

        // Verify the drop-in shader compiles cleanly on real Apple Silicon Metal GPU
        let renderer = try TreeSheetsMetalRenderer()
        if case .failure(let err) = renderer.compileCustomTransitionPipeline(for: loadedRadial) {
            XCTFail("Drop-in .metal shader failed Metal compilation: \(err)")
        }

        // Hot-reload edit: update duration & displayName of `myRadialZoom`, and delete `sub-two`
        let updatedManifest = """
        {
          "id": "myRadialZoom",
          "displayName": "My Radial Zoom v2",
          "duration": 0.50,
          "basePreset": "spatialDepth",
          "shaderFile": "my_shader.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """
        try updatedManifest.write(to: topManifestURL, atomically: true, encoding: .utf8)
        try fm.removeItem(at: sub2)

        let report2 = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)
        XCTAssertEqual(report2.errors, [])
        XCTAssertEqual(Set(report2.loadedIDs), Set(["myRadialZoom", "subOneSlide"]))
        XCTAssertEqual(registry.plugin(for: "myRadialZoom").displayName, "My Radial Zoom v2")
        XCTAssertEqual(registry.plugin(for: "myRadialZoom").defaultDuration, 0.50, accuracy: 0.001)
        XCTAssertFalse(registry.contains(id: "subTwoPreset"), "Deleted plugin must be cleanly unloaded on reload")

        // Delete all user plugins -> registry cleanly returns to exact 6 built-ins
        try fm.removeItem(at: topManifestURL)
        try fm.removeItem(at: sub1)
        let report3 = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)
        XCTAssertEqual(report3.loadedIDs, [])
        XCTAssertEqual(report3.errors, [])
        XCTAssertEqual(
            registry.allPlugins.map(\.id),
            ["smoothCameraZoom", "spatialGather", "heroZoom", "spatialDepth", "radialIris", "crossfade", "none"]
        )
    }

    // MARK: - 2. Security & Hygiene: Built-In ID Protection, Path Traversal & Malformed JSON

    func testPluginLoaderSecurityBuiltInProtectionPathTraversalAndMalformedJSON() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ts-wave41-security-\(UUID().uuidString)", isDirectory: true)
        let pluginsDir = tempRoot.appendingPathComponent("plugins", isDirectory: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // Secret file outside `plugins/`
        let outsideShader = tempRoot.appendingPathComponent("outside.metal")
        try Self.sampleCustomShaderMSL.write(to: outsideShader, atomically: true, encoding: .utf8)

        // 1. Attempt to overwrite every built-in ID
        for builtInID in ["smoothCameraZoom", "spatialGather", "heroZoom", "spatialDepth", "radialIris", "crossfade", "none"] {
            let evil = """
            {
              "id": "\(builtInID)",
              "displayName": "Hijacked \(builtInID)"
            }
            """
            try evil.write(
                to: pluginsDir.appendingPathComponent("clobber_\(builtInID).tsplugin.json"),
                atomically: true,
                encoding: .utf8
            )
        }

        // 2. Relative path traversal `../outside.metal`
        let traversalManifest = """
        {
          "id": "evilRelativeTraversal",
          "displayName": "Evil Traversal",
          "shaderFile": "../outside.metal"
        }
        """
        try traversalManifest.write(
            to: pluginsDir.appendingPathComponent("evil_rel.tsplugin.json"),
            atomically: true,
            encoding: .utf8
        )

        // 3. Absolute path traversal `/tmp/.../outside.metal`
        let absTraversalManifest = """
        {
          "id": "evilAbsoluteTraversal",
          "displayName": "Evil Abs",
          "shaderFile": "\(outsideShader.path)"
        }
        """
        try absTraversalManifest.write(
            to: pluginsDir.appendingPathComponent("evil_abs.tsplugin.json"),
            atomically: true,
            encoding: .utf8
        )

        // 4. Symlink escape inside a subfolder
        let symlinkSub = pluginsDir.appendingPathComponent("symlink-escape", isDirectory: true)
        try fm.createDirectory(at: symlinkSub, withIntermediateDirectories: true)
        let symlinkShader = symlinkSub.appendingPathComponent("escaped.metal")
        try fm.createSymbolicLink(at: symlinkShader, withDestinationURL: outsideShader)
        let symlinkManifest = """
        {
          "id": "evilSymlinkEscape",
          "displayName": "Evil Symlink",
          "shaderFile": "escaped.metal"
        }
        """
        try symlinkManifest.write(
            to: symlinkSub.appendingPathComponent("plugin.json"),
            atomically: true,
            encoding: .utf8
        )

        // 5. Malformed JSON
        try "{ not valid json !!!".write(
            to: pluginsDir.appendingPathComponent("broken.tsplugin.json"),
            atomically: true,
            encoding: .utf8
        )

        // 6. Missing shader file
        let missingShaderManifest = """
        {
          "id": "missingShaderPlugin",
          "displayName": "Missing Shader",
          "shaderFile": "does_not_exist.metal"
        }
        """
        try missingShaderManifest.write(
            to: pluginsDir.appendingPathComponent("missing_shader.tsplugin.json"),
            atomically: true,
            encoding: .utf8
        )

        // 7. One valid sibling plugin that MUST still load cleanly despite all bad neighbors
        try Self.sampleCustomShaderMSL.write(
            to: pluginsDir.appendingPathComponent("good.metal"),
            atomically: true,
            encoding: .utf8
        )
        let goodManifest = """
        {
          "id": "goodSurvivor",
          "displayName": "Good Survivor",
          "shaderFile": "good.metal"
        }
        """
        try goodManifest.write(
            to: pluginsDir.appendingPathComponent("good.tsplugin.json"),
            atomically: true,
            encoding: .utf8
        )

        let registry = HierarchyTransitionRegistry()
        let report = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)

        XCTAssertEqual(report.loadedIDs, ["goodSurvivor"])
        XCTAssertEqual(report.errors.count, 12, "Expected 7 built-in rejections + 3 traversal rejections + 1 malformed JSON + 1 missing shader")
        XCTAssertTrue(report.errors.contains { $0.contains("reserved for a built-in") })
        XCTAssertTrue(report.errors.contains { $0.contains("path traversal rejected") })
        XCTAssertTrue(report.errors.contains { $0.contains("malformed JSON") })
        XCTAssertTrue(report.errors.contains { $0.contains("does_not_exist.metal") })

        // Verify built-in display names were never clobbered
        XCTAssertEqual(registry.plugin(for: "spatialGather").displayName, "Spatial Gather & Disperse")
        XCTAssertEqual(registry.plugin(for: "radialIris").displayName, "Radial Spotlight Iris")
        XCTAssertFalse(registry.contains(id: "evilRelativeTraversal"))
        XCTAssertFalse(registry.contains(id: "evilAbsoluteTraversal"))
        XCTAssertFalse(registry.contains(id: "evilSymlinkEscape"))
        XCTAssertFalse(registry.contains(id: "missingShaderPlugin"))
        XCTAssertTrue(registry.contains(id: "goodSurvivor"))
    }

    // MARK: - 3. Built-in `RadialIrisTransitionPlugin` Real Apple Silicon Metal GPU Test

    @MainActor
    func testRadialIrisTransitionPluginRealMetalGPURenderingZoomInAndZoomOut() throws {
        let renderer = try TreeSheetsMetalRenderer()
        let plugin = RadialIrisTransitionPlugin()
        XCTAssertEqual(plugin.id, "radialIris")
        XCTAssertEqual(plugin.displayName, "Radial Spotlight Iris")
        XCTAssertEqual(plugin.customFragmentFunctionName, "ts_radial_iris_transition_fragment")
        XCTAssertNotNil(plugin.customFragmentShaderSource)

        // Verify registry ordering keeps spatialGather #1 and places radialIris after spatialDepth & before crossfade/none
        let registry = HierarchyTransitionRegistry()
        XCTAssertEqual(
            registry.allPlugins.map(\.id),
            ["smoothCameraZoom", "spatialGather", "heroZoom", "spatialDepth", "radialIris", "crossfade", "none"]
        )

        // Compile & cache runtime MSL pipeline on real Metal GPU
        let c1 = renderer.compileCustomTransitionPipeline(for: plugin)
        let c2 = renderer.compileCustomTransitionPipeline(for: plugin)
        guard case .success(let pso1) = c1, case .success(let pso2) = c2 else {
            XCTFail("RadialIrisTransitionPlugin shader failed compilation: \(renderer.lastCustomShaderError ?? "unknown")")
            return
        }
        XCTAssertTrue(pso1 === pso2, "RadialIris pipeline must be cached across 120Hz frames")

        // Render real Metal GPU frames for Zoom In and Zoom Out through MetalCanvasView
        let vp = CGSize(width: 640, height: 480)
        let doc = makeNestedSheetDocument()
        let irisConfig = CanvasHostConfiguration(
            hierarchyTransitionPluginID: RadialIrisTransitionPlugin.pluginID,
            animationsEnabled: true
        )
        let canvas = MetalCanvasView(
            frame: NSRect(origin: .zero, size: vp),
            document: doc,
            configuration: irisConfig,
            renderer: renderer
        )

        let overviewImg = try canvas.renderOffscreenImage()
        let overviewScene = canvas.controller.buildRenderScene(caretVisible: false)

        // Zoom In (`[]` -> `[1]`)
        XCTAssertTrue(doc.zoom(1))
        canvas.applyHostUpdate(document: doc, configuration: irisConfig, delegate: nil)
        let zoomInTrans = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        XCTAssertEqual(zoomInTrans.pluginID, RadialIrisTransitionPlugin.pluginID)
        XCTAssertEqual(zoomInTrans.direction, .zoomIn)

        canvas.stepDisplayLink(at: zoomInTrans.startTime + zoomInTrans.duration * 0.42)
        let zoomInMidIrisImg = try canvas.renderOffscreenImage()
        canvas.stepDisplayLink(at: zoomInTrans.startTime + zoomInTrans.duration + 0.05)
        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition)
        let deepImg = try canvas.renderOffscreenImage()
        let deepScene = canvas.controller.buildRenderScene(caretVisible: false)

        let hOverview = pixelChecksum(overviewImg)
        let hDeep = pixelChecksum(deepImg)
        let hZoomInMid = pixelChecksum(zoomInMidIrisImg)
        XCTAssertNotEqual(hOverview, hDeep)
        XCTAssertNotEqual(hZoomInMid, hOverview, "Zoom-in Radial Iris mid-frame must differ from overview")
        XCTAssertNotEqual(hZoomInMid, hDeep, "Zoom-in Radial Iris mid-frame must differ from settled deep scene")

        // Verify Radial Iris Zoom In GPU output is distinct from built-in non-iris HeroZoomMorph!
        let irisZoomInFrame = plugin.evaluate(
            progress: 0.42,
            direction: .zoomIn,
            sourceRect: CGRect(x: 220, y: 80, width: 140, height: 70),
            targetRect: CGRect(x: 16, y: 16, width: 608, height: 448),
            viewportSize: vp
        )
        let directIrisIn = try renderer.renderTransitionOffscreen(
            outgoingScene: overviewScene,
            incomingScene: deepScene,
            frame: irisZoomInFrame,
            direction: .zoomIn,
            plugin: plugin
        )
        let directHeroIn = try renderer.renderTransitionOffscreen(
            outgoingScene: overviewScene,
            incomingScene: deepScene,
            frame: irisZoomInFrame,
            direction: .zoomIn,
            plugin: HeroZoomMorphTransitionPlugin()
        )
        XCTAssertNotEqual(
            pixelChecksum(directIrisIn),
            pixelChecksum(directHeroIn),
            "RadialIris Zoom-In custom aperture shader must produce distinct GPU pixels vs default compositor"
        )

        // Zoom Out (`[1]` -> `[]`)
        XCTAssertTrue(doc.zoom(-1))
        canvas.applyHostUpdate(document: doc, configuration: irisConfig, delegate: nil)
        let zoomOutTrans = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        XCTAssertEqual(zoomOutTrans.pluginID, RadialIrisTransitionPlugin.pluginID)
        XCTAssertEqual(zoomOutTrans.direction, .zoomOut)

        canvas.stepDisplayLink(at: zoomOutTrans.startTime + zoomOutTrans.duration * 0.42)
        let zoomOutMidIrisImg = try canvas.renderOffscreenImage()
        canvas.stepDisplayLink(at: zoomOutTrans.startTime + zoomOutTrans.duration + 0.90)
        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition)
        XCTAssertFalse(canvas.controller.isAnimatingLandingPulse)

        let hZoomOutMid = pixelChecksum(zoomOutMidIrisImg)
        XCTAssertNotEqual(hZoomOutMid, hOverview, "Zoom-out Radial Iris mid-frame must differ from overview")
        XCTAssertNotEqual(hZoomOutMid, hDeep, "Zoom-out Radial Iris mid-frame must differ from deep scene")

        // Verify Radial Iris Zoom Out GPU output is distinct from built-in non-iris HeroZoomMorph!
        let irisZoomOutFrame = plugin.evaluate(
            progress: 0.42,
            direction: .zoomOut,
            sourceRect: CGRect(x: 16, y: 16, width: 608, height: 448),
            targetRect: CGRect(x: 220, y: 80, width: 140, height: 70),
            viewportSize: vp
        )
        let directIrisOut = try renderer.renderTransitionOffscreen(
            outgoingScene: deepScene,
            incomingScene: overviewScene,
            frame: irisZoomOutFrame,
            direction: .zoomOut,
            plugin: plugin
        )
        let directHeroOut = try renderer.renderTransitionOffscreen(
            outgoingScene: deepScene,
            incomingScene: overviewScene,
            frame: irisZoomOutFrame,
            direction: .zoomOut,
            plugin: HeroZoomMorphTransitionPlugin()
        )
        XCTAssertNotEqual(
            pixelChecksum(directIrisOut),
            pixelChecksum(directHeroOut),
            "RadialIris Zoom-Out custom aperture shader must produce distinct GPU pixels vs default compositor"
        )
    }
}
