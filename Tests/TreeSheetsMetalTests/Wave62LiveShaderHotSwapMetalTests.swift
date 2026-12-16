import CoreGraphics
import Foundation
import Metal
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 62 Real Apple Silicon Metal GPU verification of live `.metal` shader hot-swapping via
/// `TransitionPluginEditor.updateUserShaderSource(...)` + `TreeSheetsMetalRenderer.clearCustomTransitionPipelineCache()`
/// and zero-crash fallback rendering when an edited shader introduces broken MSL syntax.
final class Wave62LiveShaderHotSwapMetalTests: XCTestCase {

    private func makeSolidTintShader(rgb: String) -> String {
        """
        fragment float4 ts_custom_transition_fragment(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]],
            texture2d<float> outgoingTex [[texture(0)]],
            texture2d<float> incomingTex [[texture(1)]]
        ) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
            float4 outLayer = sampleTransformedLayer(outgoingTex, s, in.viewPos, vp, u.outgoingTransform, 0.0);
            float4 inLayer = sampleTransformedLayer(incomingTex, s, in.viewPos, vp, u.incomingTransform, 0.0);
            float3 blended = mix(outLayer.rgb, inLayer.rgb, clamp(u.timing.y, 0.0, 1.0));
            return float4(mix(blended, float3(\(rgb)), 0.85), 1.0);
        }
        """
    }

    private func makeTwoLevelScenes(viewportSize: CGSize = CGSize(width: 320, height: 240)) -> (CanvasRenderScene, CanvasRenderScene) {
        var sheetA = Sheet.makeEmpty(cols: 2, rows: 2)
        sheetA.root.grid?.cells[0].text = "Parent Alpha"
        sheetA.root.grid?.cells[1].text = "Parent Beta"
        sheetA.root.grid?.cells[2].text = "Parent Gamma"
        sheetA.root.grid?.cells[3].text = "Parent Delta"

        var sheetB = Sheet.makeEmpty(cols: 2, rows: 1)
        sheetB.root.grid?.cells[0].text = "Child One"
        sheetB.root.grid?.cells[1].text = "Child Two"

        let opts = ViewOptions()
        let layoutA = TreeSheetsLayout.layout(sheet: sheetA, options: opts)
        let layoutB = TreeSheetsLayout.layout(sheet: sheetB, options: opts)
        let sceneA = CanvasRenderScene(
            sheet: sheetA,
            layoutRoot: layoutA,
            options: opts,
            viewportSize: viewportSize,
            contentsScale: 1.0
        )
        let sceneB = CanvasRenderScene(
            sheet: sheetB,
            layoutRoot: layoutB,
            options: opts,
            viewportSize: viewportSize,
            contentsScale: 1.0
        )
        return (sceneA, sceneB)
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

    private func averageRGB(_ rgba: [UInt8]) -> (r: Double, g: Double, b: Double) {
        let pixelCount = max(1, rgba.count / 4)
        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var idx = 0
        while idx + 3 < rgba.count {
            sumR += Double(rgba[idx]) / 255.0
            sumG += Double(rgba[idx + 1]) / 255.0
            sumB += Double(rgba[idx + 2]) / 255.0
            idx += 4
        }
        let denom = Double(pixelCount)
        return (sumR / denom, sumG / denom, sumB / denom)
    }

    private func pixelChecksum(_ rgba: [UInt8]) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for b in rgba {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return hash
    }

    private func writeTempTransitionPlugin(
        id: String,
        shaderSource: String,
        in pluginsDir: URL
    ) throws -> (manifestURL: URL, shaderURL: URL) {
        let fm = FileManager.default
        let bundleDir = pluginsDir.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        let manifestURL = bundleDir.appendingPathComponent("manifest.tsplugin.json")
        let shaderURL = bundleDir.appendingPathComponent("custom.metal")
        let manifestJSON = """
        {
          "kind": "transition",
          "id": "\(id)",
          "displayName": "Wave62 Live HotSwap",
          "description": "Live Metal shader hot-swap test plugin",
          "duration": 0.34,
          "basePreset": "spatialGather",
          "shaderFile": "custom.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """
        try Data(manifestJSON.utf8).write(to: manifestURL, options: .atomic)
        try Data(shaderSource.utf8).write(to: shaderURL, options: .atomic)
        return (manifestURL, shaderURL)
    }

    func testLiveMetalShaderHotSwapRendersMeasurablyDistinctGPUPixels() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU device available")
        }

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ts-wave62-metal-hotswap-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let pluginsDir = tempRoot.appendingPathComponent("plugins", isDirectory: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let registry = HierarchyTransitionRegistry()
        XCTAssertEqual(registry.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        // 1. Create temporary user `.metal` transition plugin (Tint A: vivid crimson red)
        let shaderA = makeSolidTintShader(rgb: "0.95, 0.10, 0.12")
        _ = try writeTempTransitionPlugin(id: "wave62HotSwap", shaderSource: shaderA, in: pluginsDir)

        let reportA = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)
        XCTAssertEqual(reportA.loadedIDs, ["wave62HotSwap"])
        XCTAssertTrue(reportA.errors.isEmpty, "Initial shader plugin should load cleanly, got: \(reportA.errors)")

        TreeSheetsMetalShaders.clearCustomTransitionShaderValidationCache()
        let validateA = TreeSheetsMetalShaders.validateCustomTransitionShader(
            source: shaderA,
            entryPoint: "ts_custom_transition_fragment",
            device: device
        )
        XCTAssertNil(validateA, "Shader A must validate with 0 compile errors")

        // Verify readUserShaderSource reads exact shader A and entry point
        let readA = try TransitionPluginEditor.readUserShaderSource(
            pluginID: "wave62HotSwap",
            pluginsDirectory: pluginsDir,
            registry: registry
        )
        XCTAssertEqual(readA.entryPoint, "ts_custom_transition_fragment")
        XCTAssertEqual(readA.source, shaderA)

        // Render mid-transition frame (t = 0.5) on real Apple Silicon Metal GPU
        let viewport = CGSize(width: 320, height: 240)
        let (outScene, inScene) = makeTwoLevelScenes(viewportSize: viewport)
        let renderer = try TreeSheetsMetalRenderer(device: device)
        let pluginA = registry.plugin(for: "wave62HotSwap")
        let frame = pluginA.evaluate(
            progress: 0.5,
            direction: .zoomIn,
            sourceRect: CGRect(x: 40, y: 40, width: 100, height: 60),
            targetRect: CGRect(x: 10, y: 10, width: 300, height: 220),
            viewportSize: viewport
        )
        let imgA = try renderer.renderTransitionOffscreen(
            outgoingScene: outScene,
            incomingScene: inScene,
            frame: frame,
            direction: .zoomIn,
            plugin: pluginA
        )
        let rgbaA = extractRGBA(imgA)
        let avgA = averageRGB(rgbaA)
        XCTAssertGreaterThan(avgA.r, 0.70, "Shader A GPU output must be strongly red-tinted, got \(avgA)")
        XCTAssertLessThan(avgA.g, 0.35, "Shader A GPU output must have low green channel, got \(avgA)")

        // 2. Live hot-swap to distinct Shader B (vivid emerald/teal) via TransitionPluginEditor.updateUserShaderSource
        let shaderB = makeSolidTintShader(rgb: "0.08, 0.88, 0.68")
        let updateB = try TransitionPluginEditor.updateUserShaderSource(
            pluginID: "wave62HotSwap",
            source: shaderB,
            pluginsDirectory: pluginsDir,
            registry: registry
        )
        XCTAssertNil(updateB.compileError, "Shader B must compile with 0 errors, got: \(updateB.compileError ?? "")")

        // Evict custom pipeline cache and reload registry
        let evictedCount = renderer.clearCustomTransitionPipelineCache()
        XCTAssertEqual(evictedCount, 1)
        let reportB = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)
        XCTAssertEqual(reportB.loadedIDs, ["wave62HotSwap"])
        XCTAssertTrue(reportB.errors.isEmpty)
        XCTAssertEqual(registry.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        // Render t = 0.5 again with hot-swapped Shader B and assert measurably distinct GPU RGBA pixels
        let pluginB = registry.plugin(for: "wave62HotSwap")
        let imgB = try renderer.renderTransitionOffscreen(
            outgoingScene: outScene,
            incomingScene: inScene,
            frame: frame,
            direction: .zoomIn,
            plugin: pluginB
        )
        let rgbaB = extractRGBA(imgB)
        let avgB = averageRGB(rgbaB)
        XCTAssertNotEqual(pixelChecksum(rgbaA), pixelChecksum(rgbaB), "Hot-swapped shader B must produce distinct GPU pixels")
        XCTAssertLessThan(avgB.r, 0.35, "Shader B GPU output must drop red channel, got \(avgB)")
        XCTAssertGreaterThan(avgB.g, 0.65, "Shader B GPU output must boost green channel, got \(avgB)")
        XCTAssertGreaterThan(avgB.b, 0.50, "Shader B GPU output must boost blue channel, got \(avgB)")
        XCTAssertGreaterThan(abs(avgA.r - avgB.r), 0.45)
        XCTAssertGreaterThan(abs(avgB.g - avgA.g), 0.45)
    }

    func testBrokenMSLShaderUpdateReturnsCompilerDiagnosticAndRendersZeroCrashFallback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU device available")
        }

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ts-wave62-metal-broken-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let pluginsDir = tempRoot.appendingPathComponent("plugins", isDirectory: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let registry = HierarchyTransitionRegistry()
        let initialShader = makeSolidTintShader(rgb: "0.20, 0.40, 0.90")
        _ = try writeTempTransitionPlugin(id: "wave62BrokenTest", shaderSource: initialShader, in: pluginsDir)
        let initialReport = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)
        XCTAssertTrue(initialReport.errors.isEmpty)

        // Update `.metal` source to broken MSL syntax
        let brokenMSL = """
        fragment float4 ts_custom_transition_fragment( {
            THIS_IS_INTENTIONALLY_BROKEN_MSL_SYNTAX ;;;
        """
        let brokenUpdate = try TransitionPluginEditor.updateUserShaderSource(
            pluginID: "wave62BrokenTest",
            source: brokenMSL,
            pluginsDirectory: pluginsDir,
            registry: registry
        )
        XCTAssertNotNil(brokenUpdate.compileError, "Broken MSL syntax must return non-nil Metal compiler diagnostic")
        XCTAssertFalse((brokenUpdate.compileError ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let renderer = try TreeSheetsMetalRenderer(device: device)
        _ = renderer.clearCustomTransitionPipelineCache()
        let brokenReport = HierarchyTransitionPluginLoader.reload(from: pluginsDir, into: registry)
        XCTAssertNotNil(brokenReport.shaderErrorsByPluginID["wave62BrokenTest"])

        let viewport = CGSize(width: 320, height: 240)
        let (outScene, inScene) = makeTwoLevelScenes(viewportSize: viewport)
        let brokenPlugin = registry.plugin(for: "wave62BrokenTest")
        let frame = brokenPlugin.evaluate(
            progress: 0.5,
            direction: .zoomIn,
            sourceRect: CGRect(x: 40, y: 40, width: 100, height: 60),
            targetRect: CGRect(x: 10, y: 10, width: 300, height: 220),
            viewportSize: viewport
        )

        // Broken shader must fall back pixel-identically to the built-in compositor with zero crash!
        let fallbackImg = try renderer.renderTransitionOffscreen(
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
            plugin: brokenPlugin
        )
        XCTAssertNotNil(renderer.lastCustomShaderError)
        XCTAssertEqual(
            pixelChecksum(extractRGBA(brokenRenderedImg)),
            pixelChecksum(extractRGBA(fallbackImg)),
            "Broken custom MSL shader must render zero-crash built-in fallback pixels cleanly"
        )
    }
}
