import CoreGraphics
import Foundation
import Metal
import XCTest
import TreeSheetsCore
import TreeSheetsMetal

/// Wave 44 Metal tests verifying `TreeSheetsMetalRenderer.clearCustomTransitionPipelineCache()`
/// live custom shader eviction + recompilation and `#1` default `SpatialGatherTransitionPlugin` ordering.
final class Wave44MetalPipelineCacheAndFontAtlasTests: XCTestCase {

    private func makeShaderSource(tintRGB: String) -> String {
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
            float3 base = mix(outLayer.rgb, inLayer.rgb, clamp(u.timing.y, 0.0, 1.0));
            return float4(mix(base, float3(\(tintRGB)), 0.5), 1.0);
        }
        """
    }

    func testClearCustomTransitionPipelineCacheEvictsAndRecompilesEditedShaderLive() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU device available")
        }

        // SpatialGatherTransitionPlugin stays #1 default everywhere
        XCTAssertEqual(HierarchyTransitionRegistry.shared.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        let renderer = try TreeSheetsMetalRenderer(device: device)
        XCTAssertEqual(renderer.cachedCustomTransitionPipelineCount, 0)

        let pluginV1 = CustomMetalTransitionPlugin(
            id: "wave44LiveShader",
            displayName: "Wave 44 Live Shader",
            fragmentShaderSource: makeShaderSource(tintRGB: "0.9, 0.1, 0.1")
        )
        let res1 = renderer.compileCustomTransitionPipeline(for: pluginV1)
        switch res1 {
        case .success:
            break
        case .failure(let err):
            XCTFail("Expected valid v1 custom Metal shader to compile: \(err)")
        }
        XCTAssertEqual(renderer.cachedCustomTransitionPipelineCount, 1)

        // Evict cache (as triggered by live watcher / reloadAllPlugins)
        let evicted = renderer.clearCustomTransitionPipelineCache()
        XCTAssertEqual(evicted, 1)
        XCTAssertEqual(renderer.cachedCustomTransitionPipelineCount, 0)
        XCTAssertNil(renderer.lastCustomShaderError)

        // Compile broken shader -> records error and caches failure; clearCustomTransitionPipelineCache clears error too!
        let brokenPlugin = CustomMetalTransitionPlugin(
            id: "wave44LiveShader",
            displayName: "Wave 44 Broken Shader",
            fragmentShaderSource: "fragment float4 ts_custom_transition_fragment( { BROKEN SYNTAX"
        )
        if case .success = renderer.compileCustomTransitionPipeline(for: brokenPlugin) {
            XCTFail("Expected broken shader to fail compilation")
        }
        XCTAssertNotNil(renderer.lastCustomShaderError)
        XCTAssertEqual(renderer.cachedCustomTransitionPipelineCount, 1)

        let evictedBroken = renderer.clearCustomTransitionPipelineCache()
        XCTAssertEqual(evictedBroken, 1)
        XCTAssertEqual(renderer.cachedCustomTransitionPipelineCount, 0)
        XCTAssertNil(renderer.lastCustomShaderError)

        // Recompile fixed v2 shader cleanly after live edit
        let pluginV2 = CustomMetalTransitionPlugin(
            id: "wave44LiveShader",
            displayName: "Wave 44 Live Shader v2",
            fragmentShaderSource: makeShaderSource(tintRGB: "0.1, 0.8, 0.3")
        )
        let res2 = renderer.compileCustomTransitionPipeline(for: pluginV2)
        switch res2 {
        case .success:
            break
        case .failure(let err):
            XCTFail("Expected valid v2 custom Metal shader to compile after cache clear: \(err)")
        }
        XCTAssertEqual(renderer.cachedCustomTransitionPipelineCount, 1)
        XCTAssertNil(renderer.lastCustomShaderError)
    }

    func testGlyphAtlasRefreshesOnFontBoundsChangeAndSkipsNoOpCancel() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU device available")
        }
        let renderer = try TreeSheetsMetalRenderer(device: device)
        let atlas = renderer.glyphAtlas

        // Seed initial configuration
        XCTAssertFalse(try atlas.syncFontConfiguration(font: "Helvetica Neue", fixedFont: "Menlo", baseSize: 12.0, backingScale: 2.0))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 0)

        // Identical re-sync (e.g., cancelled font dialog or clamped no-op) must NOT reset atlas
        XCTAssertFalse(try atlas.syncFontConfiguration(font: "Helvetica Neue", fixedFont: "Menlo", baseSize: 12.0, backingScale: 2.0))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 0)

        // Changing font family refreshes atlas cleanly
        XCTAssertTrue(try atlas.syncFontConfiguration(font: "Georgia", fixedFont: "Menlo", baseSize: 12.0, backingScale: 2.0))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 1)

        // Changing fixed font refreshes atlas cleanly
        XCTAssertTrue(try atlas.syncFontConfiguration(font: "Georgia", fixedFont: "Courier New", baseSize: 12.0, backingScale: 2.0))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 2)

        // Changing baseSize to C++ bounds (10 and 20) refreshes atlas cleanly
        XCTAssertTrue(try atlas.syncFontConfiguration(
            font: "Georgia",
            fixedFont: "Courier New",
            baseSize: Double(TreeSheetsConstants.maxDefaultTextSize),
            backingScale: 2.0
        ))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 3)

        XCTAssertTrue(try atlas.syncFontConfiguration(
            font: "Georgia",
            fixedFont: "Courier New",
            baseSize: Double(TreeSheetsConstants.minDefaultTextSize),
            backingScale: 2.0
        ))
        XCTAssertEqual(atlas.fontConfigurationResetCount, 4)
    }
}
