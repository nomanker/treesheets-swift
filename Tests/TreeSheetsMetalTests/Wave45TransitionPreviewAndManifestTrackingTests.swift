import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

/// Wave 45 Metal GPU & Registry tests covering:
/// 1. 1-Click Live Interactive Transition Preview (`CanvasInteractionController.triggerTransitionPreview` &
///    `MetalCanvasView.triggerTransitionPreview`) across `spatialGather`, `radialIris`, and a user custom
///    `.metal` shader plugin — verifying zero mutation to `doc.view`/`doc.selection`/`dirty`/`canUndo`,
///    distinct mid-preview GPU pixels, speed preset scaling, and clean 0% `CADisplayLink` idle settle.
/// 2. `HierarchyTransitionRegistry` & `HierarchyTransitionPluginLoader` manifest URL tracking across
///    reload, partial removal, `unregister(id:)`, and `unregisterUserPlugins()`.
final class Wave45TransitionPreviewAndManifestTrackingTests: XCTestCase {

    // MARK: - Helpers

    private func makeNestedSheetDocument() -> SheetDocument {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 2)
        sheet.root.grid?.cells[0].text = "Overview"
        sheet.root.grid?.cells[0].background = 0xf0f6ff
        sheet.root.grid?.cells[1].text = "Hero Focus"
        sheet.root.grid?.cells[1].background = 0xffe8c2
        sheet.root.grid?.cells[2].text = "Metrics"
        sheet.root.grid?.cells[2].background = 0xe8f7ee

        var c0 = Cell(text: "Child 1"); c0.background = 0xd8f5e3
        var c1 = Cell(text: "Child 2"); c1.background = 0xffe3e3
        var c2 = Cell(text: "Child 3"); c2.background = 0xe3ecff
        var c3 = Cell(text: "Child 4"); c3.background = 0xf6e6ff
        var subGrid = try! Grid(cols: 2, rows: 2, cells: [c0, c1, c2, c3])
        subGrid.widths = [44, 44]
        sheet.root.grid?.cells[1].grid = subGrid

        sheet.root.grid?.cells[3].text = "Notes"
        sheet.root.grid?.cells[3].background = 0xfceef5
        sheet.root.grid?.cells[4].text = "Tasks"
        sheet.root.grid?.cells[4].background = 0xeef2ff
        sheet.root.grid?.cells[5].text = "Archive"
        sheet.root.grid?.cells[5].background = 0xf3f4f6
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

    private static let customPreviewShaderMSL: String = #"""
    fragment float4 ts_wave45_preview_tint_fragment(
        TransitionVaryings in [[stage_in]],
        constant TransitionCompositeUniforms &u [[buffer(0)]],
        texture2d<float> outgoingTex [[texture(0)]],
        texture2d<float> incomingTex [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
        float t = clamp(u.timing.x, 0.0, 1.0);
        float4 outLayer = sampleTransformedLayer(outgoingTex, s, in.viewPos, vp, u.outgoingTransform, 0.0);
        float4 inLayer = sampleTransformedLayer(incomingTex, s, in.viewPos, vp, u.incomingTransform, 0.0);
        float envelope = sin(3.14159265 * t);
        float3 mixed = mix(outLayer.rgb, inLayer.rgb, t);
        float3 tinted = mix(mixed, float3(0.18, 0.72, 0.96), envelope * 0.45);
        return float4(clamp(tinted, 0.0, 1.0), 1.0);
    }
    """#

    // MARK: - 1. Live 120Hz Interactive Transition Preview

    @MainActor
    func testLiveTransitionPreviewNonDestructiveGPUPixelsAndZeroIdleSettle() throws {
        let tempPluginsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave45-preview-plugins-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempPluginsDir, withIntermediateDirectories: true)
        defer {
            HierarchyTransitionRegistry.shared.unregisterUserPlugins()
            try? FileManager.default.removeItem(at: tempPluginsDir)
        }

        // Install a user custom `.metal` transition plugin into `HierarchyTransitionRegistry.shared`
        let customFolder = tempPluginsDir.appendingPathComponent("wave45-tint", isDirectory: true)
        try FileManager.default.createDirectory(at: customFolder, withIntermediateDirectories: true)
        let customManifest = """
        {
          "kind": "transition",
          "id": "wave45TintPreview",
          "displayName": "Wave 45 Cyan Tint",
          "description": "Custom Metal shader for live preview GPU verification.",
          "duration": 0.36,
          "basePreset": "spatialGather",
          "shaderFile": "tint.metal",
          "fragmentFunction": "ts_wave45_preview_tint_fragment"
        }
        """
        try Data(customManifest.utf8).write(to: customFolder.appendingPathComponent("manifest.tsplugin.json"))
        try Data(Self.customPreviewShaderMSL.utf8).write(to: customFolder.appendingPathComponent("tint.metal"))
        let loadReport = HierarchyTransitionPluginLoader.reload(from: tempPluginsDir, into: .shared)
        XCTAssertEqual(loadReport.errors, [])
        XCTAssertEqual(loadReport.loadedIDs, ["wave45TintPreview"])

        // Host a real MetalCanvasView inside an NSWindow so DisplayLink lifecycle runs identically to GUI mode
        let renderer = try TreeSheetsMetalRenderer()
        let doc = makeNestedSheetDocument()
        let initialView = doc.doc.view
        let initialSelection = doc.doc.selection
        let initialDirty = doc.dirty
        let initialCanUndo = doc.canUndo

        let cfg = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            hierarchyTransitionDurationScale: HierarchyTransitionSpeedPreset.cinematic.durationScale,
            animationsEnabled: true
        )
        let frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        let canvas = MetalCanvasView(
            frame: frame,
            document: doc,
            configuration: cfg,
            renderer: renderer
        )
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()
        canvas.renderNow()

        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition)
        XCTAssertFalse(canvas.isDisplayLinkActive, "Idle canvas must start with DisplayLink paused/stopped")

        let baselineImage = try canvas.renderOffscreenImage()
        let baselineHash = pixelChecksum(baselineImage)

        // Instant (`none`) plugin must NOT start an animation or activate DisplayLink
        XCTAssertFalse(canvas.triggerTransitionPreview(pluginID: InstantTransitionPlugin.pluginID, now: 10.0))
        XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition)
        XCTAssertFalse(canvas.isDisplayLinkActive)

        // Preview each of: spatialGather, radialIris, and custom `.metal` plugin
        let pluginIDsToPreview = [
            SpatialGatherTransitionPlugin.pluginID,
            RadialIrisTransitionPlugin.pluginID,
            "wave45TintPreview"
        ]
        var midPreviewHashes: [String: UInt64] = [:]

        for (index, pluginID) in pluginIDsToPreview.enumerated() {
            let t0: CFTimeInterval = 100.0 + Double(index) * 10.0
            let started = canvas.triggerTransitionPreview(pluginID: pluginID, now: t0)
            XCTAssertTrue(started, "Preview must start for '\(pluginID)'")
            XCTAssertTrue(canvas.controller.isAnimatingHierarchyTransition, "Active transition must be running for '\(pluginID)'")
            XCTAssertTrue(canvas.isDisplayLinkActive, "120Hz DisplayLink must be active during preview of '\(pluginID)'")

            let active = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
            let plugin = HierarchyTransitionRegistry.shared.plugin(for: pluginID)
            let expectedDuration = plugin.defaultDuration * HierarchyTransitionSpeedPreset.cinematic.durationScale
            XCTAssertEqual(active.pluginID, pluginID)
            XCTAssertEqual(active.duration, expectedDuration, accuracy: 0.0001)
            XCTAssertEqual(active.fromView, initialView)
            XCTAssertEqual(active.toView, initialView)

            // Step to mid-preview (~45%) and render real Apple Silicon Metal GPU pixels
            canvas.stepDisplayLink(at: t0 + expectedDuration * 0.45)
            XCTAssertTrue(canvas.controller.isAnimatingHierarchyTransition)
            XCTAssertTrue(canvas.isDisplayLinkActive)

            let midImage = try canvas.renderOffscreenImage()
            let midHash = pixelChecksum(midImage)
            XCTAssertNotEqual(
                midHash,
                baselineHash,
                "Mid-preview GPU pixels for '\(pluginID)' must be visibly distinct from settled baseline"
            )
            midPreviewHashes[pluginID] = midHash

            // Verify ZERO mutation to document state during preview
            XCTAssertEqual(doc.doc.view, initialView, "Preview must never mutate doc.view")
            XCTAssertEqual(doc.doc.selection, initialSelection, "Preview must never mutate doc.selection")
            XCTAssertEqual(doc.dirty, initialDirty, "Preview must never dirty the document")
            XCTAssertEqual(doc.canUndo, initialCanUndo, "Preview must never push onto undo stack")

            // Advance past completion and confirm clean 0% DisplayLink idle settle
            canvas.stepDisplayLink(at: t0 + expectedDuration + 0.05)
            XCTAssertFalse(canvas.controller.isAnimatingHierarchyTransition, "Transition must finish cleanly after duration")
            XCTAssertFalse(canvas.isDisplayLinkActive, "DisplayLink must return to 0% idle after preview completes")

            let settledImage = try canvas.renderOffscreenImage()
            XCTAssertEqual(
                pixelChecksum(settledImage),
                baselineHash,
                "Settled frame after preview of '\(pluginID)' must match original baseline pixel-for-pixel"
            )
        }

        // Confirm distinct GPU rendering across the 3 different transition plugins
        XCTAssertEqual(Set(midPreviewHashes.values).count, 3, "spatialGather, radialIris, and custom .metal preview frames must render distinct GPU pixels")

        // Verify Fast speed preset shortens preview duration proportionally
        let fastCfg = CanvasHostConfiguration(
            hierarchyTransitionPluginID: SpatialGatherTransitionPlugin.pluginID,
            hierarchyTransitionDurationScale: HierarchyTransitionSpeedPreset.fast.durationScale,
            animationsEnabled: true
        )
        canvas.applyHostUpdate(document: doc, configuration: fastCfg, delegate: nil)
        XCTAssertTrue(canvas.triggerTransitionPreview(pluginID: SpatialGatherTransitionPlugin.pluginID, now: 500.0))
        let fastActive = try XCTUnwrap(canvas.controller.activeHierarchyTransition)
        XCTAssertEqual(
            fastActive.duration,
            SpatialGatherTransitionPlugin().defaultDuration * HierarchyTransitionSpeedPreset.fast.durationScale,
            accuracy: 0.0001
        )
        canvas.stepDisplayLink(at: 505.0)
        XCTAssertFalse(canvas.isDisplayLinkActive)
        window.contentView = nil
    }

    // MARK: - 2. HierarchyTransitionRegistry Manifest URL Tracking Across Reload & Unload

    func testHierarchyTransitionRegistryManifestURLTrackingAcrossReloadAndUnload() throws {
        let registry = HierarchyTransitionRegistry()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave45-manifest-track-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. SpatialGather remains #1 default and built-ins never report a user manifest URL
        XCTAssertEqual(registry.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)
        for builtInID in HierarchyTransitionRegistry.builtInPluginIDs {
            XCTAssertNil(registry.userPluginManifestURL(for: builtInID))
            XCTAssertNil(HierarchyTransitionPluginLoader.userPluginManifestURL(for: builtInID, in: registry))
        }

        // 2. Write a top-level manifest AND a nested folder manifest
        let topLevelManifest = tempDir.appendingPathComponent("alpha.tsplugin.json")
        try Data("""
        {
          "kind": "transition",
          "id": "wave45Alpha",
          "displayName": "Wave 45 Alpha",
          "duration": 0.25,
          "basePreset": "heroZoom"
        }
        """.utf8).write(to: topLevelManifest)

        let nestedDir = tempDir.appendingPathComponent("beta-bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let nestedManifest = nestedDir.appendingPathComponent("manifest.tsplugin.json")
        try Data("""
        {
          "kind": "transition",
          "id": "wave45Beta",
          "displayName": "Wave 45 Beta",
          "duration": 0.30,
          "basePreset": "spatialGather"
        }
        """.utf8).write(to: nestedManifest)

        let report1 = HierarchyTransitionPluginLoader.reload(from: tempDir, into: registry)
        XCTAssertEqual(report1.errors, [])
        XCTAssertEqual(Set(report1.loadedIDs), ["wave45Alpha", "wave45Beta"])
        XCTAssertEqual(
            registry.userPluginManifestURL(for: "wave45Alpha")?.standardizedFileURL,
            topLevelManifest.standardizedFileURL
        )
        XCTAssertEqual(
            HierarchyTransitionPluginLoader.userPluginManifestURL(for: "wave45Beta", in: registry)?.standardizedFileURL,
            nestedManifest.standardizedFileURL
        )

        // 3. Remove `alpha` on disk and reload -> alpha URL cleared, beta URL preserved
        try FileManager.default.removeItem(at: topLevelManifest)
        let report2 = HierarchyTransitionPluginLoader.reload(from: tempDir, into: registry)
        XCTAssertEqual(report2.errors, [])
        XCTAssertEqual(report2.loadedIDs, ["wave45Beta"])
        XCTAssertNil(registry.userPluginManifestURL(for: "wave45Alpha"))
        XCTAssertEqual(
            registry.userPluginManifestURL(for: "wave45Beta")?.standardizedFileURL,
            nestedManifest.standardizedFileURL
        )

        // 4. `unregister(id:)` clears single entry
        registry.unregister(id: "wave45Beta")
        XCTAssertNil(registry.userPluginManifestURL(for: "wave45Beta"))
        XCTAssertFalse(registry.contains(id: "wave45Beta"))

        // 5. Reload again, then `unregisterUserPlugins()` clears all tracked manifest URLs while keeping built-ins intact
        let report3 = HierarchyTransitionPluginLoader.reload(from: tempDir, into: registry)
        XCTAssertEqual(report3.loadedIDs, ["wave45Beta"])
        XCTAssertNotNil(registry.userPluginManifestURL(for: "wave45Beta"))

        registry.unregisterUserPlugins()
        XCTAssertNil(registry.userPluginManifestURL(for: "wave45Beta"))
        XCTAssertEqual(registry.loadedUserPluginIDs, [])
        XCTAssertEqual(registry.allPlugins.first?.id, SmoothCameraZoomTransitionPlugin.pluginID)
        XCTAssertEqual(registry.allPlugins.count, HierarchyTransitionRegistry.builtInPluginIDs.count)
    }
}
