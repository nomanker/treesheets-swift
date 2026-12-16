import Metal
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

final class Wave53ScaffoldShaderMetalTests: XCTestCase {

    func testScaffoldTransitionShaderCompilesAndValidatesCleanlyOnMetalGPU() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal GPU unavailable in this environment")
        }

        // Built-in IDs alias stays in sync and protects spatialGather as #1 default
        XCTAssertEqual(HierarchyTransitionRegistry.builtInIDs, HierarchyTransitionRegistry.builtInPluginIDs)
        XCTAssertTrue(HierarchyTransitionRegistry.builtInIDs.contains(SpatialGatherTransitionPlugin.pluginID))
        XCTAssertEqual(HierarchyTransitionRegistry.shared.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)

        // Direct validation via Wave 52's validator must return nil (0 compile errors)
        TreeSheetsMetalShaders.clearCustomTransitionShaderValidationCache()
        let validationError = TreeSheetsMetalShaders.validateCustomTransitionShader(
            source: HierarchyTransitionPluginLoader.scaffoldTransitionShaderMSL,
            entryPoint: HierarchyTransitionPluginLoader.scaffoldTransitionFragmentFunctionName,
            device: device
        )
        XCTAssertNil(
            validationError,
            "Scaffolded custom transition Metal shader must validate with 0 errors, got: \(validationError ?? "")"
        )

        // Verify the assembled custom fragment shader pairs with built-in `ts_transition_vertex` into a valid MTLRenderPipelineState
        let builtInLib = try device.makeLibrary(source: TreeSheetsMetalShaders.mslSource, options: MTLCompileOptions())
        let vertFn = try XCTUnwrap(builtInLib.makeFunction(name: "ts_transition_vertex"))
        let fullSource = TreeSheetsMetalShaders.assembledCustomTransitionShaderSource(
            HierarchyTransitionPluginLoader.scaffoldTransitionShaderMSL
        )
        let customLib = try device.makeLibrary(source: fullSource, options: MTLCompileOptions())
        let fragFn = try XCTUnwrap(
            customLib.makeFunction(name: HierarchyTransitionPluginLoader.scaffoldTransitionFragmentFunctionName)
        )
        XCTAssertEqual(fragFn.functionType, .fragment)

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertFn
        desc.fragmentFunction = fragFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: desc)
        XCTAssertNotNil(pipeline)
    }
}
