import Foundation
import CoreGraphics
import ImageIO
import Metal
import QuartzCore
import simd
import UniformTypeIdentifiers
import TreeSheetsCore

// MARK: - Camera & Interactive Overlay State

public struct CanvasCamera: Hashable, Codable, Sendable {
    public var panX: Double
    public var panY: Double
    public var zoom: Double

    public init(panX: Double = 0.0, panY: Double = 0.0, zoom: Double = 1.0) {
        self.panX = panX
        self.panY = panY
        self.zoom = max(0.05, min(64.0, zoom))
    }

    public func screenToDocument(_ screenPoint: CGPoint) -> CGPoint {
        let z = max(1e-6, zoom)
        return CGPoint(
            x: (Double(screenPoint.x) - panX) / z,
            y: (Double(screenPoint.y) - panY) / z
        )
    }

    public func documentToScreen(_ documentPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: Double(documentPoint.x) * zoom + panX,
            y: Double(documentPoint.y) * zoom + panY
        )
    }

    public func screenToDocument(_ screenRect: CGRect) -> CGRect {
        let origin = screenToDocument(screenRect.origin)
        let z = max(1e-6, zoom)
        return CGRect(
            x: origin.x,
            y: origin.y,
            width: screenRect.width / z,
            height: screenRect.height / z
        )
    }

    public func documentToScreen(_ documentRect: CGRect) -> CGRect {
        let origin = documentToScreen(documentRect.origin)
        return CGRect(
            x: origin.x,
            y: origin.y,
            width: documentRect.width * zoom,
            height: documentRect.height * zoom
        )
    }

    public func visibleDocumentRect(viewportSize: CGSize) -> CGRect {
        screenToDocument(CGRect(origin: .zero, size: viewportSize))
    }
}

public struct InlineEditRenderState: Hashable, Sendable {
    public var cellPath: CellPath
    public var scalarStart: Int
    public var scalarEnd: Int
    public var markedScalarRange: Range<Int>?
    public var caretVisible: Bool

    public init(
        cellPath: CellPath,
        scalarStart: Int,
        scalarEnd: Int? = nil,
        markedScalarRange: Range<Int>? = nil,
        caretVisible: Bool = true
    ) {
        self.cellPath = cellPath
        self.scalarStart = scalarStart
        self.scalarEnd = scalarEnd ?? scalarStart
        self.markedScalarRange = markedScalarRange
        self.caretVisible = caretVisible
    }
}

public struct PictureResizePreview: Hashable, Sendable {
    public var cellPath: CellPath
    public var previewRect: CGRect

    public init(cellPath: CellPath, previewRect: CGRect) {
        self.cellPath = cellPath
        self.previewRect = previewRect
    }
}

public struct DragDropIndicator: Hashable, Sendable {
    public var rect: CGRect
    public var isCopy: Bool

    public init(rect: CGRect, isCopy: Bool = false) {
        self.rect = rect
        self.isCopy = isCopy
    }
}

public struct CanvasRenderScene: Sendable {
    public var sheet: Sheet
    public var layoutRoot: LayoutBox
    public var options: ViewOptions
    public var viewportSize: CGSize
    public var contentsScale: CGFloat
    public var camera: CanvasCamera
    public var extraSelections: [GridSelection]
    public var hoveredPath: CellPath?
    public var hoveredSelection: GridSelection?
    public var hoverFoldIconRect: CGRect?
    public var hoverCheckRect: CGRect?
    public var hoverNoteRect: CGRect?
    public var formulaResults: [CellPath: String]
    public var inlineEdit: InlineEditRenderState?
    public var picturePreview: PictureResizePreview?
    public var dragIndicator: DragDropIndicator?
    public var canvasBackground: UInt32
    public var inverted: Bool
    /// Optional post-zoom-out landing pulse rect (in document coordinates) highlighting the exited cell.
    public var landingPulseRect: CGRect?
    public var landingPulseOpacity: Float

    public init(
        sheet: Sheet,
        layoutRoot: LayoutBox,
        options: ViewOptions = ViewOptions(),
        viewportSize: CGSize,
        contentsScale: CGFloat = 2.0,
        camera: CanvasCamera = CanvasCamera(),
        extraSelections: [GridSelection] = [],
        hoveredPath: CellPath? = nil,
        hoveredSelection: GridSelection? = nil,
        hoverFoldIconRect: CGRect? = nil,
        hoverCheckRect: CGRect? = nil,
        hoverNoteRect: CGRect? = nil,
        formulaResults: [CellPath: String] = [:],
        inlineEdit: InlineEditRenderState? = nil,
        picturePreview: PictureResizePreview? = nil,
        dragIndicator: DragDropIndicator? = nil,
        canvasBackground: UInt32? = nil,
        inverted: Bool = false,
        landingPulseRect: CGRect? = nil,
        landingPulseOpacity: Float = 0.0
    ) {
        self.sheet = sheet
        self.layoutRoot = layoutRoot
        self.options = options
        self.viewportSize = viewportSize
        self.contentsScale = max(1.0, contentsScale)
        self.camera = camera
        self.extraSelections = extraSelections
        self.hoveredPath = hoveredPath
        self.hoveredSelection = hoveredSelection
        self.hoverFoldIconRect = hoverFoldIconRect
        self.hoverCheckRect = hoverCheckRect
        self.hoverNoteRect = hoverNoteRect
        self.formulaResults = formulaResults
        self.inlineEdit = inlineEdit
        self.picturePreview = picturePreview
        self.dragIndicator = dragIndicator
        self.canvasBackground = canvasBackground ?? sheet.root.background
        self.inverted = inverted
        self.landingPulseRect = landingPulseRect
        self.landingPulseOpacity = landingPulseOpacity
    }
}

public struct RenderFrameStats: Sendable {
    public var cpuPrepareMs: Double
    public var gpuExecutionMs: Double
    public var sdfInstanceCount: Int
    public var glyphQuadCount: Int
    public var imageQuadCount: Int
    public var drawBatchCount: Int

    public init(
        cpuPrepareMs: Double = 0.0,
        gpuExecutionMs: Double = 0.0,
        sdfInstanceCount: Int = 0,
        glyphQuadCount: Int = 0,
        imageQuadCount: Int = 0,
        drawBatchCount: Int = 0
    ) {
        self.cpuPrepareMs = cpuPrepareMs
        self.gpuExecutionMs = gpuExecutionMs
        self.sdfInstanceCount = sdfInstanceCount
        self.glyphQuadCount = glyphQuadCount
        self.imageQuadCount = imageQuadCount
        self.drawBatchCount = drawBatchCount
    }
}

// MARK: - TreeSheetsMetalRenderer

public final class TreeSheetsMetalRenderer {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let pipelines: TreeSheetsMetalPipelines
    public let glyphAtlas: TreeSheetsGlyphAtlas
    public let imageCache: TreeSheetsImageTextureCache

    private static let ringBufferCount = 3

    private final class FrameBufferSlot {
        let uniformBuffer: MTLBuffer
        let transitionUniformBuffer: MTLBuffer
        var sdfBuffer: MTLBuffer?
        var sdfCapacity: Int = 0
        var glyphBuffer: MTLBuffer?
        var glyphCapacity: Int = 0
        var imageBuffer: MTLBuffer?
        var imageCapacity: Int = 0

        init(device: MTLDevice, index: Int) throws {
            guard let uBuf = device.makeBuffer(
                length: MemoryLayout<MetalUniforms>.stride,
                options: .storageModeShared
            ),
            let tBuf = device.makeBuffer(
                length: MemoryLayout<TransitionCompositeUniforms>.stride,
                options: .storageModeShared
            ) else {
                throw TreeSheetsMetalError.textureCreationFailed
            }
            uBuf.label = "TreeSheets.Uniforms.\(index)"
            tBuf.label = "TreeSheets.TransitionUniforms.\(index)"
            self.uniformBuffer = uBuf
            self.transitionUniformBuffer = tBuf
        }

        func uploadSDF(_ items: [SDFRectInstance], device: MTLDevice) -> MTLBuffer? {
            guard !items.isEmpty else { return nil }
            ensureBuffer(
                buffer: &sdfBuffer,
                capacity: &sdfCapacity,
                requiredCount: items.count,
                stride: MemoryLayout<SDFRectInstance>.stride,
                device: device,
                label: "TreeSheets.SDFBuffer"
            )
            guard let buf = sdfBuffer else { return nil }
            items.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    memcpy(buf.contents(), base, src.count)
                }
            }
            return buf
        }

        func uploadGlyphs(_ items: [GlyphInstance], device: MTLDevice) -> MTLBuffer? {
            guard !items.isEmpty else { return nil }
            ensureBuffer(
                buffer: &glyphBuffer,
                capacity: &glyphCapacity,
                requiredCount: items.count,
                stride: MemoryLayout<GlyphInstance>.stride,
                device: device,
                label: "TreeSheets.GlyphBuffer"
            )
            guard let buf = glyphBuffer else { return nil }
            items.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    memcpy(buf.contents(), base, src.count)
                }
            }
            return buf
        }

        func uploadImages(_ items: [ImageQuadInstance], device: MTLDevice) -> MTLBuffer? {
            guard !items.isEmpty else { return nil }
            ensureBuffer(
                buffer: &imageBuffer,
                capacity: &imageCapacity,
                requiredCount: items.count,
                stride: MemoryLayout<ImageQuadInstance>.stride,
                device: device,
                label: "TreeSheets.ImageBuffer"
            )
            guard let buf = imageBuffer else { return nil }
            items.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    memcpy(buf.contents(), base, src.count)
                }
            }
            return buf
        }

        private func ensureBuffer(
            buffer: inout MTLBuffer?,
            capacity: inout Int,
            requiredCount: Int,
            stride: Int,
            device: MTLDevice,
            label: String
        ) {
            if requiredCount <= capacity, buffer != nil {
                return
            }
            var nextCap = max(256, capacity > 0 ? capacity : 256)
            while nextCap < requiredCount {
                nextCap *= 2
            }
            let newBuf = device.makeBuffer(length: nextCap * stride, options: .storageModeShared)
            newBuf?.label = label
            buffer = newBuf
            capacity = newBuf != nil ? nextCap : 0
        }
    }

    private enum DrawBatch {
        case sdf(start: Int, count: Int)
        case monoGlyph(pageIndex: Int, start: Int, count: Int)
        case colorGlyph(pageIndex: Int, start: Int, count: Int)
        case image(texture: MTLTexture, start: Int, count: Int)
    }

    private struct PreparedFrame {
        var sdfInstances: [SDFRectInstance] = []
        var glyphInstances: [GlyphInstance] = []
        var imageInstances: [ImageQuadInstance] = []
        var batches: [DrawBatch] = []

        mutating func addSDF(_ instance: SDFRectInstance) {
            let idx = sdfInstances.count
            sdfInstances.append(instance)
            if case .sdf(let start, let count) = batches.last {
                batches[batches.count - 1] = .sdf(start: start, count: count + 1)
            } else {
                batches.append(.sdf(start: idx, count: 1))
            }
        }

        mutating func addGlyph(_ quad: PositionedGlyphQuad) {
            let idx = glyphInstances.count
            glyphInstances.append(quad.instance)
            if quad.isColor {
                if case .colorGlyph(let page, let start, let count) = batches.last, page == quad.pageIndex {
                    batches[batches.count - 1] = .colorGlyph(pageIndex: page, start: start, count: count + 1)
                } else {
                    batches.append(.colorGlyph(pageIndex: quad.pageIndex, start: idx, count: 1))
                }
            } else {
                if case .monoGlyph(let page, let start, let count) = batches.last, page == quad.pageIndex {
                    batches[batches.count - 1] = .monoGlyph(pageIndex: page, start: start, count: count + 1)
                } else {
                    batches.append(.monoGlyph(pageIndex: quad.pageIndex, start: idx, count: 1))
                }
            }
        }

        mutating func addImage(_ instance: ImageQuadInstance, texture: MTLTexture) {
            let idx = imageInstances.count
            imageInstances.append(instance)
            if case .image(let prevTex, let start, let count) = batches.last, prevTex === texture {
                batches[batches.count - 1] = .image(texture: prevTex, start: start, count: count + 1)
            } else {
                batches.append(.image(texture: texture, start: idx, count: 1))
            }
        }
    }

    private struct CustomTransitionPipelineKey: Hashable {
        let pluginID: String
        let functionName: String
        let sourceHash: UInt64
        let sourceLength: Int
    }

    private let frameSemaphore = DispatchSemaphore(value: ringBufferCount)
    private var ringSlots: [FrameBufferSlot] = []
    private let outgoingTransitionSlot: FrameBufferSlot
    private var ringCursor: Int = 0
    private var cachedOffscreenTexture: MTLTexture? = nil
    private var transitionOutgoingTexture: MTLTexture? = nil
    private var transitionIncomingTexture: MTLTexture? = nil
    private var cachedOutgoingTransitionToken: UUID? = nil
    private var customTransitionPipelines: [CustomTransitionPipelineKey: Result<MTLRenderPipelineState, Error>] = [:]
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public private(set) var lastRenderStats: RenderFrameStats = RenderFrameStats()
    /// Records the most recent custom `.metal` transition shader compile/link error (if any) while falling back safely.
    public private(set) var lastCustomShaderError: String? = nil

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), pixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        guard let dev = device else {
            throw TreeSheetsMetalError.metalDeviceUnavailable
        }
        guard let queue = dev.makeCommandQueue() else {
            throw TreeSheetsMetalError.commandQueueCreationFailed
        }
        self.device = dev
        self.commandQueue = queue
        self.pipelines = try TreeSheetsMetalPipelines(device: dev, pixelFormat: pixelFormat)
        self.glyphAtlas = try TreeSheetsGlyphAtlas(device: dev)
        self.imageCache = TreeSheetsImageTextureCache(device: dev, commandQueue: queue)
        self.outgoingTransitionSlot = try FrameBufferSlot(device: dev, index: 99)
        for i in 0..<Self.ringBufferCount {
            self.ringSlots.append(try FrameBufferSlot(device: dev, index: i))
        }
    }

    /// Prunes GPU photo textures not referenced by any active picture key (`upstream/src/system.h:925-938`).
    @discardableResult
    public func pruneImageCache(retainingKeys keys: Set<String>) -> Int {
        imageCache.prune(retaining: keys)
    }

    @discardableResult
    public func pruneImageCache(retaining pictures: [TreeSheetsCore.Picture]) -> Int {
        let keys = Set(pictures.map { TreeSheetsPictures.pictureName($0) })
        return imageCache.prune(retaining: keys)
    }

    public func clearImageCache() {
        imageCache.removeAll()
    }

    // MARK: - 120Hz Interactive CAMetalDrawable Rendering

    public func render(scene: CanvasRenderScene, to drawable: CAMetalDrawable) {
        frameSemaphore.wait()
        let slotIndex = ringCursor
        ringCursor = (ringCursor + 1) % Self.ringBufferCount
        let slot = ringSlots[slotIndex]

        let tPrepareStart = CACurrentMediaTime()
        guard let prepared = try? buildPreparedFrame(for: scene),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            frameSemaphore.signal()
            return
        }
        let cpuPrepareMs = (CACurrentMediaTime() - tPrepareStart) * 1000.0
        lastRenderStats = RenderFrameStats(
            cpuPrepareMs: cpuPrepareMs,
            gpuExecutionMs: lastRenderStats.gpuExecutionMs,
            sdfInstanceCount: prepared.sdfInstances.count,
            glyphQuadCount: prepared.glyphInstances.count,
            imageQuadCount: prepared.imageInstances.count,
            drawBatchCount: prepared.batches.count
        )
        cmdBuf.label = "TreeSheets.InteractiveFrame"
        let sem = frameSemaphore
        cmdBuf.addCompletedHandler { _ in
            sem.signal()
        }

        encodeRenderPass(
            scene: scene,
            prepared: prepared,
            slot: slot,
            targetTexture: drawable.texture,
            commandBuffer: cmdBuf
        )
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    // MARK: - 120Hz GPU Hierarchy Transition Compositing

    private func acquireTransitionTexture(
        slot: inout MTLTexture?,
        pixelW: Int,
        pixelH: Int,
        label: String
    ) throws -> MTLTexture {
        if let existing = slot,
           existing.width == pixelW,
           existing.height == pixelH {
            return existing
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: pixelW,
            height: pixelH,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw TreeSheetsMetalError.textureCreationFailed
        }
        tex.label = "\(label).\(pixelW)x\(pixelH)"
        slot = tex
        return tex
    }

    public func invalidateTransitionCache() {
        cachedOutgoingTransitionToken = nil
    }

    /// Number of runtime-compiled custom `.metal` transition pipelines currently cached on this renderer.
    public var cachedCustomTransitionPipelineCount: Int {
        customTransitionPipelines.count
    }

    /// Evicts all runtime-compiled custom `.metal` transition pipelines so hot-reloaded shader edits
    /// compile fresh on the very next hierarchy transition.
    @discardableResult
    public func clearCustomTransitionPipelineCache() -> Int {
        let removed = customTransitionPipelines.count
        customTransitionPipelines.removeAll(keepingCapacity: false)
        lastCustomShaderError = nil
        cachedOutgoingTransitionToken = nil
        return removed
    }

    private static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash
    }

    /// Compiles and caches a runtime `.metal` transition fragment shader for `plugin`, keyed by
    /// `(pluginID, functionName, shaderSourceHash)`. If compilation fails, records `lastCustomShaderError`
    /// and returns `.failure` so rendering falls back gracefully to `pipelines.transitionPipeline`.
    public func compileCustomTransitionPipeline(
        for plugin: any HierarchyTransitionPlugin
    ) -> Result<MTLRenderPipelineState, Error> {
        guard let rawSource = plugin.customFragmentShaderSource else {
            return .success(pipelines.transitionPipeline)
        }
        let fnName = plugin.customFragmentFunctionName
        let key = CustomTransitionPipelineKey(
            pluginID: plugin.id,
            functionName: fnName,
            sourceHash: Self.fnv1a64(rawSource),
            sourceLength: rawSource.utf8.count
        )
        if let cached = customTransitionPipelines[key] {
            if case .failure(let err) = cached {
                lastCustomShaderError = err.localizedDescription
            }
            return cached
        }

        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let err = TreeSheetsMetalError.shaderCompilationFailed(
                "Custom transition shader source for plugin '\(plugin.id)' is empty."
            )
            lastCustomShaderError = err.localizedDescription
            customTransitionPipelines[key] = .failure(err)
            return .failure(err)
        }

        let fullSource: String
        if trimmed.contains("#include <metal_stdlib>") {
            fullSource = rawSource
        } else {
            fullSource = TreeSheetsMetalShaders.customTransitionPrelude + "\n" + rawSource
        }

        do {
            let options = MTLCompileOptions()
            let library = try device.makeLibrary(source: fullSource, options: options)
            guard let fragFn = library.makeFunction(name: fnName) else {
                let err = TreeSheetsMetalError.shaderCompilationFailed(
                    "Missing custom transition fragment function '\(fnName)' in plugin '\(plugin.id)'."
                )
                lastCustomShaderError = err.localizedDescription
                customTransitionPipelines[key] = .failure(err)
                return .failure(err)
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.label = "TreeSheets.CustomTransition.\(plugin.id)"
            desc.vertexFunction = pipelines.transitionVertexFunction
            desc.fragmentFunction = fragFn
            guard let attachment = desc.colorAttachments[0] else {
                let err = TreeSheetsMetalError.shaderCompilationFailed("Missing color attachment 0.")
                lastCustomShaderError = err.localizedDescription
                customTransitionPipelines[key] = .failure(err)
                return .failure(err)
            }
            attachment.pixelFormat = pipelines.pixelFormat
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha

            let pso = try device.makeRenderPipelineState(descriptor: desc)
            customTransitionPipelines[key] = .success(pso)
            return .success(pso)
        } catch {
            let err = TreeSheetsMetalError.shaderCompilationFailed(error.localizedDescription)
            lastCustomShaderError = err.localizedDescription
            customTransitionPipelines[key] = .failure(err)
            return .failure(err)
        }
    }

    private func resolvedTransitionPipeline(
        for plugin: (any HierarchyTransitionPlugin)?
    ) -> MTLRenderPipelineState {
        guard let plugin, plugin.customFragmentShaderSource != nil else {
            return pipelines.transitionPipeline
        }
        switch compileCustomTransitionPipeline(for: plugin) {
        case .success(let customPipeline):
            return customPipeline
        case .failure:
            return pipelines.transitionPipeline
        }
    }

    private func transitionBackdropRGBA(for scene: CanvasRenderScene) -> SIMD4<Float> {
        let base = rgba(scene.canvasBackground, alpha: 1.0)
        if scene.inverted {
            return SIMD4<Float>(1.0 - base.x, 1.0 - base.y, 1.0 - base.z, 1.0)
        }
        return base
    }

    private func transitionFocusRingRGBA(for scene: CanvasRenderScene) -> SIMD4<Float> {
        // Crisp macOS system accent blue (brightened slightly on dark/inverted canvases for clear contrast).
        scene.inverted
            ? SIMD4<Float>(0.32, 0.68, 1.0, 0.95)
            : SIMD4<Float>(0.08, 0.48, 0.96, 0.92)
    }

    private func encodeTransitionCompositePass(
        outgoingTexture: MTLTexture,
        incomingTexture: MTLTexture,
        incomingScene: CanvasRenderScene,
        frame: HierarchyTransitionFrame,
        direction: HierarchyTransitionDirection,
        plugin: (any HierarchyTransitionPlugin)?,
        slot: FrameBufferSlot,
        targetTexture: MTLTexture,
        commandBuffer: MTLCommandBuffer
    ) {
        let backdrop = transitionBackdropRGBA(for: incomingScene)
        var uniforms = TransitionCompositeUniforms(
            viewportSize: incomingScene.viewportSize,
            contentsScale: incomingScene.contentsScale,
            frame: frame,
            incomingOnTop: direction != .zoomOut,
            focusRingColor: transitionFocusRingRGBA(for: incomingScene),
            backdropColor: backdrop
        )
        memcpy(
            slot.transitionUniformBuffer.contents(),
            &uniforms,
            MemoryLayout<TransitionCompositeUniforms>.stride
        )

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = targetTexture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(backdrop.x),
            green: Double(backdrop.y),
            blue: Double(backdrop.z),
            alpha: 1.0
        )

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.label = "TreeSheets.HierarchyTransitionComposite"
        encoder.setRenderPipelineState(resolvedTransitionPipeline(for: plugin))
        encoder.setVertexBuffer(slot.transitionUniformBuffer, offset: 0, index: 0)
        encoder.setFragmentBuffer(slot.transitionUniformBuffer, offset: 0, index: 0)
        encoder.setFragmentTexture(outgoingTexture, index: 0)
        encoder.setFragmentTexture(incomingTexture, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()
    }

    /// Renders a 120Hz Metal GPU composited hierarchy transition frame directly to `drawable`.
    /// The outgoing level is rendered once into a private GPU texture on the transition's first frame
    /// and reused across all subsequent 120Hz frames with zero CPU readback.
    public func renderTransition(
        transitionToken: UUID,
        outgoingScene: CanvasRenderScene,
        incomingScene: CanvasRenderScene,
        frame: HierarchyTransitionFrame,
        direction: HierarchyTransitionDirection,
        plugin: (any HierarchyTransitionPlugin)? = nil,
        to drawable: CAMetalDrawable
    ) {
        let pixelW = max(1, drawable.texture.width)
        let pixelH = max(1, drawable.texture.height)
        guard let outTex = try? acquireTransitionTexture(
            slot: &transitionOutgoingTexture,
            pixelW: pixelW,
            pixelH: pixelH,
            label: "TreeSheets.TransitionOutgoing"
        ),
        let inTex = try? acquireTransitionTexture(
            slot: &transitionIncomingTexture,
            pixelW: pixelW,
            pixelH: pixelH,
            label: "TreeSheets.TransitionIncoming"
        ) else {
            render(scene: incomingScene, to: drawable)
            return
        }

        frameSemaphore.wait()
        let slotIndex = ringCursor
        ringCursor = (ringCursor + 1) % Self.ringBufferCount
        let slot = ringSlots[slotIndex]

        let tPrepareStart = CACurrentMediaTime()
        let needsOutgoingCapture = (cachedOutgoingTransitionToken != transitionToken)
        let preparedOutgoing: PreparedFrame? = needsOutgoingCapture ? (try? buildPreparedFrame(for: outgoingScene)) : nil
        guard let preparedIncoming = try? buildPreparedFrame(for: incomingScene),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            frameSemaphore.signal()
            return
        }
        let cpuPrepareMs = (CACurrentMediaTime() - tPrepareStart) * 1000.0
        lastRenderStats = RenderFrameStats(
            cpuPrepareMs: cpuPrepareMs,
            gpuExecutionMs: lastRenderStats.gpuExecutionMs,
            sdfInstanceCount: preparedIncoming.sdfInstances.count,
            glyphQuadCount: preparedIncoming.glyphInstances.count,
            imageQuadCount: preparedIncoming.imageInstances.count,
            drawBatchCount: preparedIncoming.batches.count + 1
        )
        cmdBuf.label = "TreeSheets.HierarchyTransitionFrame"
        let sem = frameSemaphore
        cmdBuf.addCompletedHandler { _ in
            sem.signal()
        }

        if let preparedOutgoing {
            encodeRenderPass(
                scene: outgoingScene,
                prepared: preparedOutgoing,
                slot: outgoingTransitionSlot,
                targetTexture: outTex,
                commandBuffer: cmdBuf
            )
            cachedOutgoingTransitionToken = transitionToken
        }

        encodeRenderPass(
            scene: incomingScene,
            prepared: preparedIncoming,
            slot: slot,
            targetTexture: inTex,
            commandBuffer: cmdBuf
        )

        encodeTransitionCompositePass(
            outgoingTexture: outTex,
            incomingTexture: inTex,
            incomingScene: incomingScene,
            frame: frame,
            direction: direction,
            plugin: plugin,
            slot: slot,
            targetTexture: drawable.texture,
            commandBuffer: cmdBuf
        )

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    /// Offscreen GPU transition renderer for deterministic pixel-level Metal tests.
    public func renderTransitionOffscreen(
        outgoingScene: CanvasRenderScene,
        incomingScene: CanvasRenderScene,
        frame: HierarchyTransitionFrame,
        direction: HierarchyTransitionDirection,
        plugin: (any HierarchyTransitionPlugin)? = nil
    ) throws -> CGImage {
        let pixelW = max(1, Int(ceil(incomingScene.viewportSize.width * incomingScene.contentsScale)))
        let pixelH = max(1, Int(ceil(incomingScene.viewportSize.height * incomingScene.contentsScale)))
        let outTex = try acquireTransitionTexture(
            slot: &transitionOutgoingTexture,
            pixelW: pixelW,
            pixelH: pixelH,
            label: "TreeSheets.OffscreenTransitionOutgoing"
        )
        let inTex = try acquireTransitionTexture(
            slot: &transitionIncomingTexture,
            pixelW: pixelW,
            pixelH: pixelH,
            label: "TreeSheets.OffscreenTransitionIncoming"
        )
        let finalTex = try acquireOffscreenTexture(pixelW: pixelW, pixelH: pixelH)

        let preparedOut = try buildPreparedFrame(for: outgoingScene)
        let preparedIn = try buildPreparedFrame(for: incomingScene)

        frameSemaphore.wait()
        let slotIndex = ringCursor
        ringCursor = (ringCursor + 1) % Self.ringBufferCount
        let slot = ringSlots[slotIndex]
        defer { frameSemaphore.signal() }

        guard let cmdBuf = commandQueue.makeCommandBuffer() else {
            throw TreeSheetsMetalError.commandQueueCreationFailed
        }
        cmdBuf.label = "TreeSheets.OffscreenTransitionFrame"

        encodeRenderPass(
            scene: outgoingScene,
            prepared: preparedOut,
            slot: outgoingTransitionSlot,
            targetTexture: outTex,
            commandBuffer: cmdBuf
        )
        encodeRenderPass(
            scene: incomingScene,
            prepared: preparedIn,
            slot: slot,
            targetTexture: inTex,
            commandBuffer: cmdBuf
        )
        encodeTransitionCompositePass(
            outgoingTexture: outTex,
            incomingTexture: inTex,
            incomingScene: incomingScene,
            frame: frame,
            direction: direction,
            plugin: plugin,
            slot: slot,
            targetTexture: finalTex,
            commandBuffer: cmdBuf
        )

        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        cachedOutgoingTransitionToken = nil

        let stride = pixelW * 4
        let totalBytes = stride * pixelH
        guard let rawPtr = malloc(totalBytes) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        finalTex.getBytes(
            rawPtr,
            bytesPerRow: stride,
            from: MTLRegionMake2D(0, 0, pixelW, pixelH),
            mipmapLevel: 0
        )
        guard let cfData = CFDataCreateWithBytesNoCopy(
            kCFAllocatorDefault,
            rawPtr.assumingMemoryBound(to: UInt8.self),
            totalBytes,
            kCFAllocatorMalloc
        ) else {
            free(rawPtr)
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        guard let provider = CGDataProvider(data: cfData) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        guard let cgImage = CGImage(
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: srgbColorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        return cgImage
    }

    // MARK: - Offscreen CGImage & PNG Export / GPU Pixel Testing

    private func acquireOffscreenTexture(pixelW: Int, pixelH: Int) throws -> MTLTexture {
        if let existing = cachedOffscreenTexture,
           existing.width == pixelW,
           existing.height == pixelH {
            return existing
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: pixelW,
            height: pixelH,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let offscreenTex = device.makeTexture(descriptor: desc) else {
            throw TreeSheetsMetalError.textureCreationFailed
        }
        offscreenTex.label = "TreeSheets.OffscreenTarget.\(pixelW)x\(pixelH)"
        cachedOffscreenTexture = offscreenTex
        return offscreenTex
    }

    public func renderOffscreen(scene: CanvasRenderScene) throws -> CGImage {
        let pixelW = max(1, Int(ceil(scene.viewportSize.width * scene.contentsScale)))
        let pixelH = max(1, Int(ceil(scene.viewportSize.height * scene.contentsScale)))
        let offscreenTex = try acquireOffscreenTexture(pixelW: pixelW, pixelH: pixelH)

        let tPrepareStart = CACurrentMediaTime()
        let prepared = try buildPreparedFrame(for: scene)
        let cpuPrepareMs = (CACurrentMediaTime() - tPrepareStart) * 1000.0

        frameSemaphore.wait()
        let slotIndex = ringCursor
        ringCursor = (ringCursor + 1) % Self.ringBufferCount
        let slot = ringSlots[slotIndex]
        defer { frameSemaphore.signal() }

        guard let cmdBuf = commandQueue.makeCommandBuffer() else {
            throw TreeSheetsMetalError.commandQueueCreationFailed
        }
        cmdBuf.label = "TreeSheets.OffscreenFrame"

        let tSubmit = CACurrentMediaTime()
        encodeRenderPass(
            scene: scene,
            prepared: prepared,
            slot: slot,
            targetTexture: offscreenTex,
            commandBuffer: cmdBuf
        )
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        let hwGpuMs = (cmdBuf.gpuEndTime > cmdBuf.gpuStartTime && cmdBuf.gpuStartTime > 0)
            ? (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0
            : (CACurrentMediaTime() - tSubmit) * 1000.0

        lastRenderStats = RenderFrameStats(
            cpuPrepareMs: cpuPrepareMs,
            gpuExecutionMs: hwGpuMs,
            sdfInstanceCount: prepared.sdfInstances.count,
            glyphQuadCount: prepared.glyphInstances.count,
            imageQuadCount: prepared.imageInstances.count,
            drawBatchCount: prepared.batches.count
        )

        let stride = pixelW * 4
        let totalBytes = stride * pixelH
        guard let rawPtr = malloc(totalBytes) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        offscreenTex.getBytes(
            rawPtr,
            bytesPerRow: stride,
            from: MTLRegionMake2D(0, 0, pixelW, pixelH),
            mipmapLevel: 0
        )

        guard let cfData = CFDataCreateWithBytesNoCopy(
            kCFAllocatorDefault,
            rawPtr.assumingMemoryBound(to: UInt8.self),
            totalBytes,
            kCFAllocatorMalloc
        ) else {
            free(rawPtr)
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        guard let provider = CGDataProvider(data: cfData) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        guard let cgImage = CGImage(
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: srgbColorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        return cgImage
    }

    public func renderPNGData(scene: CanvasRenderScene) throws -> Data {
        let cgImage = try renderOffscreen(scene: scene)
        let mutableData = CFDataCreateMutable(kCFAllocatorDefault, 0)!
        guard let dest = CGImageDestinationCreateWithData(mutableData, "public.png" as CFString, 1, nil) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        return mutableData as Data
    }

    /// Encodes a `CGImage` as Lossless WebP (`upstream/src/document.h:2109-2115`), trying `ImageIO`
    /// (`UTType.webP`) first and falling back to the built-in RFC 9649 `VP8L` lossless encoder when macOS
    /// ImageIO has no WebP destination registered. Always verifies `RIFF....WEBP` magic bytes.
    public static func encodeLosslessWebP(cgImage: CGImage) throws -> Data {
        let mutableData = CFDataCreateMutable(kCFAllocatorDefault, 0)!
        if let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.webP.identifier as CFString,
            1,
            nil
        ) {
            let options: CFDictionary = [
                kCGImageDestinationLossyCompressionQuality: 1.0
            ] as CFDictionary
            CGImageDestinationAddImage(dest, cgImage, options)
            if CGImageDestinationFinalize(dest) {
                let candidate = mutableData as Data
                if isWebPData(candidate) {
                    return candidate
                }
            }
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let drew = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ptr = buf.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.setBlendMode(.copy)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }

        // Unpremultiply semi-transparent pixels for straight RGBA VP8L encoding.
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let a = Int(rgba[i + 3])
            if a == 0 {
                rgba[i] = 0
                rgba[i + 1] = 0
                rgba[i + 2] = 0
            } else if a < 255 {
                rgba[i] = UInt8(min(255, (Int(rgba[i]) * 255 + (a / 2)) / a))
                rgba[i + 1] = UInt8(min(255, (Int(rgba[i + 1]) * 255 + (a / 2)) / a))
                rgba[i + 2] = UInt8(min(255, (Int(rgba[i + 2]) * 255 + (a / 2)) / a))
            }
        }

        let encoded = try TreeSheetsWebPEncoder.encodeLosslessWebP(rgba: rgba, width: width, height: height)
        guard isWebPData(encoded) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        return encoded
    }

    public static func isWebPData(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        return data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46 // "RIFF"
            && data[8] == 0x57 && data[9] == 0x45 && data[10] == 0x42 && data[11] == 0x50 // "WEBP"
    }

    public func renderLosslessWebPData(scene: CanvasRenderScene) throws -> Data {
        let cgImage = try renderOffscreen(scene: scene)
        return try Self.encodeLosslessWebP(cgImage: cgImage)
    }

    // MARK: - Render Pass Encoding

    private func encodeRenderPass(
        scene: CanvasRenderScene,
        prepared: PreparedFrame,
        slot: FrameBufferSlot,
        targetTexture: MTLTexture,
        commandBuffer: MTLCommandBuffer
    ) {
        let scale = Double(scene.contentsScale)
        let isUnitZoom = abs(scene.camera.zoom - 1.0) < 1e-4
        let effectivePanX = isUnitZoom ? (scene.camera.panX * scale).rounded() / scale : scene.camera.panX
        let effectivePanY = isUnitZoom ? (scene.camera.panY * scale).rounded() / scale : scene.camera.panY

        var uniforms = MetalUniforms(
            viewportWidth: Float(max(1.0, scene.viewportSize.width)),
            viewportHeight: Float(max(1.0, scene.viewportSize.height)),
            panX: Float(effectivePanX),
            panY: Float(effectivePanY),
            zoom: Float(scene.camera.zoom),
            contentsScale: Float(scene.contentsScale),
            inverted: scene.inverted
        )
        memcpy(slot.uniformBuffer.contents(), &uniforms, MemoryLayout<MetalUniforms>.stride)

        let sdfBuf = slot.uploadSDF(prepared.sdfInstances, device: device)
        let glyphBuf = slot.uploadGlyphs(prepared.glyphInstances, device: device)
        let imageBuf = slot.uploadImages(prepared.imageInstances, device: device)

        let (rawBgR, rawBgG, rawBgB) = TreeSheetsColor.normalizedComponents(scene.canvasBackground)
        let bgR = scene.inverted ? (1.0 - Double(rawBgR)) : Double(rawBgR)
        let bgG = scene.inverted ? (1.0 - Double(rawBgG)) : Double(rawBgG)
        let bgB = scene.inverted ? (1.0 - Double(rawBgB)) : Double(rawBgB)
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = targetTexture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(
            red: bgR,
            green: bgG,
            blue: bgB,
            alpha: 1.0
        )

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }
        encoder.label = "TreeSheets.2DRenderPass"
        encoder.setViewport(
            MTLViewport(
                originX: 0,
                originY: 0,
                width: Double(targetTexture.width),
                height: Double(targetTexture.height),
                znear: 0.0,
                zfar: 1.0
            )
        )

        let sdfStride = MemoryLayout<SDFRectInstance>.stride
        let glyphStride = MemoryLayout<GlyphInstance>.stride
        let imageStride = MemoryLayout<ImageQuadInstance>.stride

        for batch in prepared.batches {
            switch batch {
            case .sdf(let start, let count):
                guard let sdfBuf, count > 0 else { continue }
                encoder.setRenderPipelineState(pipelines.sdfPipeline)
                encoder.setVertexBuffer(sdfBuf, offset: start * sdfStride, index: 0)
                encoder.setVertexBuffer(slot.uniformBuffer, offset: 0, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)

            case .monoGlyph(let pageIndex, let start, let count):
                guard let glyphBuf, let tex = glyphAtlas.monoTexture(at: pageIndex), count > 0 else { continue }
                encoder.setRenderPipelineState(pipelines.monoGlyphPipeline)
                encoder.setVertexBuffer(glyphBuf, offset: start * glyphStride, index: 0)
                encoder.setVertexBuffer(slot.uniformBuffer, offset: 0, index: 1)
                encoder.setFragmentTexture(tex, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)

            case .colorGlyph(let pageIndex, let start, let count):
                guard let glyphBuf, let tex = glyphAtlas.colorTexture(at: pageIndex), count > 0 else { continue }
                encoder.setRenderPipelineState(pipelines.colorGlyphPipeline)
                encoder.setVertexBuffer(glyphBuf, offset: start * glyphStride, index: 0)
                encoder.setVertexBuffer(slot.uniformBuffer, offset: 0, index: 1)
                encoder.setFragmentTexture(tex, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)

            case .image(let texture, let start, let count):
                guard let imageBuf, count > 0 else { continue }
                encoder.setRenderPipelineState(pipelines.imagePipeline)
                encoder.setVertexBuffer(imageBuf, offset: start * imageStride, index: 0)
                encoder.setVertexBuffer(slot.uniformBuffer, offset: 0, index: 1)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            }
        }

        encoder.endEncoding()
    }

    // MARK: - Scene Traversal, Frustum Culling & Batch Assembly

    private struct DeferredPhoto {
        let texture: MTLTexture
        let instance: ImageQuadInstance
    }

    /// O(log N) binary search matching `Grid::OverlappingRange` in upstream `grid.h:232-245`.
    @inline(__always)
    private static func overlappingIndexRange(
        count: Int,
        lo: Double,
        hi: Double,
        minAt: (Int) -> Double,
        maxAt: (Int) -> Double
    ) -> Range<Int> {
        guard count > 0, lo <= hi else { return 0..<0 }
        var first = 0
        var n = count
        while first < n {
            let mid = (first + n) >> 1
            if maxAt(mid) < lo {
                first = mid + 1
            } else {
                n = mid
            }
        }
        var f = first
        var last = count
        while f < last {
            let mid = (f + last) >> 1
            if minAt(mid) <= hi {
                f = mid + 1
            } else {
                last = mid
            }
        }
        return first..<last
    }

    private func buildPreparedFrame(for scene: CanvasRenderScene) throws -> PreparedFrame {
        // `upstream/src/document.h:1850-1864`: reset shaped-line and glyph atlas caches
        // whenever font family, fixed font family, base text size, or backing scale changes.
        try glyphAtlas.syncFontConfiguration(
            font: scene.options.font,
            fixedFont: scene.options.fixedFont,
            baseSize: scene.options.baseSize,
            backingScale: Double(scene.contentsScale)
        )
        try glyphAtlas.beginFrame()

        let cullRect = scene.camera
            .visibleDocumentRect(viewportSize: scene.viewportSize)
            .insetBy(dx: -24.0, dy: -24.0)
        let cullMinX = Double(cullRect.minX)
        let cullMaxX = Double(cullRect.maxX)
        let cullMinY = Double(cullRect.minY)
        let cullMaxY = Double(cullRect.maxY)
        let effectivePixelScale = scene.camera.zoom * Double(scene.contentsScale)
        let snapBaseline = abs(scene.camera.zoom - 1.0) < 1e-4

        var frame = PreparedFrame()
        var deferredPhotos: [DeferredPhoto] = []
        var glyphQuads: [PositionedGlyphQuad] = []
        var decorations: [TextDecorationSegment] = []
        var deferredCheckboxes: [LayoutBox] = []
        var deferredNotes: [LayoutBox] = []

        // Document page backdrop if parentBg differs from outer canvasBackground
        let docSize = TreeSheetsLayout.documentSize(for: scene.layoutRoot)
        if scene.layoutRoot.parentBg != scene.canvasBackground {
            frame.addSDF(
                SDFRectInstance(
                    rect: SIMD4<Float>(0.0, 0.0, Float(docSize.width), Float(docSize.height)),
                    fillColor: rgba(scene.layoutRoot.parentBg, alpha: 1.0)
                )
            )
        }

        // Breadcrumbs when zoomed into a sub-view (including evaluated formulas, matching `upstream/src/document.h:454`)
        let crumbs = TreeSheetsLayout.breadcrumbs(for: scene.sheet, formulaResults: scene.formulaResults)
        for (idx, crumb) in crumbs.enumerated() {
            let cx = 6.0 + Double(idx) * 12.0
            let cy = 14.0 + Double(idx) * 14.0
            guard cy + 6.0 >= cullMinY && cy - 18.0 <= cullMaxY else { continue }
            try glyphAtlas.layoutPlainTextQuads(
                text: crumb,
                originX: cx,
                baselineY: cy,
                fontSize: 12.0,
                color: 0x888888,
                options: scene.options,
                effectivePixelScale: effectivePixelScale,
                snapBaselineToPixelGrid: snapBaseline,
                intoQuads: &glyphQuads
            )
        }

        // Recursive frustum-culled tree walk (with O(log cols + log rows) subgrid windowing)
        func visit(box: LayoutBox, parentGap: Double, isRoot: Bool) throws {
            guard box.x + box.w + 6.0 >= cullMinX,
                  box.x - 6.0 <= cullMaxX,
                  box.y + box.h + 6.0 >= cullMinY,
                  box.y - 6.0 <= cullMaxY else {
                return
            }

            let c = box.cell
            let hasHeader = !c.text.isEmpty || c.image >= 0 || !box.lines.isEmpty

            // 1. Cell background
            if c.draw == 0 && box.bg != box.parentBg {
                frame.addSDF(
                    SDFRectInstance(
                        rect: SIMD4<Float>(
                            Float(box.x - 1.0),
                            Float(box.y - 1.0),
                            Float(box.w + 2.0),
                            Float(box.h + 2.0)
                        ),
                        fillColor: rgba(box.bg, alpha: 1.0)
                    )
                )
            } else if c.draw != 0 && !box.tiny && (hasHeader || c.grid != nil) {
                // `upstream/src/cell.h:196-208`: bubble (`DS_BLOBSHIER`) & line (`DS_BLOBLINE`) pills draw flat rounded rects without extra drop shadow.
                if c.draw == 1 {
                    frame.addSDF(
                        SDFRectInstance(
                            rect: SIMD4<Float>(
                                Float(box.x - parentGap),
                                Float(box.y - parentGap),
                                Float(box.minW + 2.0 * parentGap),
                                Float(box.minH + 2.0 * parentGap)
                            ),
                            fillColor: rgba(box.bg, alpha: 1.0),
                            cornerRadius: Float(scene.options.roundness)
                        )
                    )
                } else if hasHeader {
                    frame.addSDF(
                        SDFRectInstance(
                            rect: SIMD4<Float>(
                                Float(box.x + 1.0 - parentGap),
                                Float(box.y + 1.0 - parentGap + box.vshift),
                                Float(box.tw + 2.0 * parentGap + 2.0),
                                Float(box.th + 2.0 * parentGap + 2.0)
                            ),
                            fillColor: rgba(box.bg, alpha: 1.0),
                            cornerRadius: Float(scene.options.roundness)
                        )
                    )
                }
            }

            // 2. Folded grid plus badge OR embedded photo
            if let img = box.image, let imgFrame = TreeSheetsLayout.imageOrBadgeFrame(in: box) {
                if img.imageIndex == TreeSheetsLayout.foldedGridImageIndex {
                    emitFoldBadge(in: imgFrame, into: &frame)
                } else if img.imageIndex >= 0,
                          img.imageIndex < scene.sheet.images.count,
                          scene.picturePreview?.cellPath != box.path {
                    let pic = scene.sheet.images[img.imageIndex]
                    if let tex = imageCache.texture(for: pic) {
                        let opacity: Float = box.filtered ? 0.35 : 1.0
                        deferredPhotos.append(
                            DeferredPhoto(
                                texture: tex,
                                instance: ImageQuadInstance(
                                    rect: simdRect(imgFrame),
                                    cornerRadius: 0.0,
                                    opacity: opacity
                                )
                            )
                        )
                    }
                }
            }

            // 3. Inline editing selection highlight (drawn behind glyphs)
            let isEditingThisCell = (scene.inlineEdit?.cellPath == box.path)
            if let edit = scene.inlineEdit, isEditingThisCell, edit.scalarStart != edit.scalarEnd {
                let hiRects = TreeSheetsLayout.selectionHighlightRects(
                    in: box,
                    scalarStart: edit.scalarStart,
                    scalarEnd: edit.scalarEnd,
                    options: scene.options
                )
                let selFill = rgba(scene.options.cursorColor, alpha: 0.30)
                for hr in hiRects {
                    frame.addSDF(
                        SDFRectInstance(
                            rect: simdRect(hr),
                            fillColor: selFill,
                            cornerRadius: 1.5
                        )
                    )
                }
            }

            // 4. Text lines (or tiny micro-bars), culled per-line so tall multi-line cells skip off-screen CTLine runs
            if !box.lines.isEmpty, box.x <= cullMaxX + 4.0 {
                for (lineIdx, line) in box.lines.enumerated() {
                    let ty = box.vshift + Double(lineIdx) * box.lineH
                    let lineTop = box.y + ty
                    if lineTop + box.lineH + 6.0 < cullMinY || lineTop - 4.0 > cullMaxY {
                        continue
                    }
                    if box.tiny {
                        if line.width > 0 && box.x + line.width >= cullMinX {
                            // `upstream/src/text.h:942-975`: searchfound -> searchColor, filtered -> gray, tag -> tag fg, else 0x808080; word-segmented when `!fast`.
                            let barColor = TreeSheetsLayout.tinyLineColor(for: box, in: scene.sheet, searchColor: scene.options.searchColor)
                            let barRGBA = rgba(barColor, alpha: 1.0)
                            let y = lineTop + 0.5
                            for span in TreeSheetsLayout.tinyLineWordSpans(for: line, fast: scene.options.fast) {
                                frame.addSDF(
                                    SDFRectInstance(
                                        rect: SIMD4<Float>(
                                            Float(box.x + span.start),
                                            Float(y),
                                            Float(box.x + span.end),
                                            Float(y)
                                        ),
                                        strokeColor: barRGBA,
                                        strokeWidth: 1.0,
                                        shapeKind: .lineSegment
                                    )
                                )
                            }
                        }
                    } else {
                        let textX = box.x + TreeSheetsLayout.textOffset(in: box, line: line)
                        if textX > cullMaxX + 8.0 || textX + line.width + 16.0 < cullMinX {
                            continue
                        }
                        let baselineY = lineTop + 2.0 + box.ascent
                        try glyphAtlas.layoutLineQuads(
                            line: line,
                            originX: textX,
                            baselineY: baselineY,
                            fontSize: box.fontSize,
                            ascent: box.ascent,
                            options: scene.options,
                            found: box.found,
                            filtered: box.filtered,
                            effectivePixelScale: effectivePixelScale,
                            snapBaselineToPixelGrid: snapBaseline,
                            intoQuads: &glyphQuads,
                            intoDecorations: &decorations
                        )
                    }
                }
            }

            // 5. Checkbox & Note indicators
            if !isEditingThisCell,
               !box.tiny,
               !box.lines.isEmpty,
               let firstScalar = c.text.unicodeScalars.first,
               (firstScalar.value == 0x2610 || firstScalar.value == 0x2611) {
                deferredCheckboxes.append(box)
            }
            if !c.note.isEmpty && !box.tiny && !isRoot {
                deferredNotes.append(box)
            }

            // 6. Recurse into visible children (using O(log cols + log rows) binary windowing on large grids),
            // then draw grid lines & rounded grid border
            if !box.children.isEmpty {
                if let g = c.grid,
                   g.cols >= 1,
                   g.rows >= 1,
                   box.children.count == g.cols * g.rows,
                   box.children.count >= 24 {
                    let cols = g.cols
                    let colRange = Self.overlappingIndexRange(
                        count: cols,
                        lo: cullMinX - 6.0,
                        hi: cullMaxX + 6.0,
                        minAt: { box.children[$0].x },
                        maxAt: { let cb = box.children[$0]; return cb.x + cb.w }
                    )
                    let rowRange = Self.overlappingIndexRange(
                        count: g.rows,
                        lo: cullMinY - 6.0,
                        hi: cullMaxY + 6.0,
                        minAt: { box.children[$0 * cols].y },
                        maxAt: { let rb = box.children[$0 * cols]; return rb.y + rb.h }
                    )
                    if !colRange.isEmpty && !rowRange.isEmpty {
                        for row in rowRange {
                            let rowBase = row * cols
                            for col in colRange {
                                try visit(box: box.children[rowBase + col], parentGap: box.gap, isRoot: false)
                            }
                        }
                    }
                } else {
                    for child in box.children {
                        try visit(box: child, parentGap: box.gap, isRoot: false)
                    }
                }
                emitGridLines(for: box, options: scene.options, cullRect: cullRect, into: &frame)
            }
        }

        try visit(box: scene.layoutRoot, parentGap: 0.0, isRoot: true)

        // Emit Pass 2: Photos
        for photo in deferredPhotos {
            frame.addImage(photo.instance, texture: photo.texture)
        }

        // Emit Pass 3: Glyphs (monochrome & Apple Color Emoji)
        for quad in glyphQuads {
            frame.addGlyph(quad)
        }

        // Emit Pass 4: Overlays (underlines, strikethroughs, checkboxes, notes, selections, inline caret/IME, picture resizer, drag indicator)
        for dec in decorations {
            frame.addSDF(
                SDFRectInstance(
                    rect: simdRect(dec.rect),
                    fillColor: rgba(dec.color, alpha: 1.0)
                )
            )
        }

        for cbBox in deferredCheckboxes {
            emitCheckbox(for: cbBox, options: scene.options, into: &frame)
        }

        for noteBox in deferredNotes {
            frame.addSDF(
                SDFRectInstance(
                    rect: SIMD4<Float>(
                        Float(noteBox.x + noteBox.w - 6.0),
                        Float(noteBox.y - 1.0),
                        7.0,
                        7.0
                    ),
                    fillColor: rgba(noteBox.cell.color, alpha: 1.0),
                    shapeKind: .noteTriangle
                )
            )
        }

        // Hover shade overlay (`upstream/src/document.h:515-525, 1741-1745`): supports both cell hover and thin-border hover
        let resolvedHoverSelection: GridSelection? = {
            if let explicit = scene.hoveredSelection {
                return explicit
            }
            if let hoveredPath = scene.hoveredPath, hoveredPath != scene.layoutRoot.path {
                return scene.sheet.selectionFor(path: hoveredPath)
            }
            return nil
        }()
        if (scene.options.hoverShadow || scene.dragIndicator != nil),
           let hoverSel = resolvedHoverSelection {
            emitSelectionMark(
                selection: hoverSel,
                in: scene.layoutRoot,
                sheet: scene.sheet,
                primary: false,
                editing: false,
                hover: true,
                hoverShadow: scene.options.hoverShadow,
                hoverShadowColor: scene.options.hoverShadowColor,
                into: &frame
            )
        }

        // Extra selections
        for extra in scene.extraSelections {
            emitSelectionMark(
                selection: extra,
                in: scene.layoutRoot,
                sheet: scene.sheet,
                primary: false,
                editing: false,
                hover: false,
                hoverShadow: false,
                hoverShadowColor: scene.options.hoverShadowColor,
                into: &frame
            )
        }

        // Primary selection
        if let primarySel = scene.sheet.selection, scene.picturePreview == nil {
            let isEditing = (scene.inlineEdit != nil)
            emitSelectionMark(
                selection: primarySel,
                in: scene.layoutRoot,
                sheet: scene.sheet,
                primary: true,
                editing: isEditing,
                hover: false,
                hoverShadow: false,
                hoverShadowColor: scene.options.hoverShadowColor,
                into: &frame
            )
        }

        // Interactive badge hover highlights (`upstream/src/document.h:1746-1752`) — drawn after selections so hovered
        // fold/checkbox/note badges stay clearly highlighted even on the selected cell.
        if let pulseRect = scene.landingPulseRect, !pulseRect.isEmpty, scene.landingPulseOpacity > 0.005 {
            let alpha = min(1.0, max(0.0, scene.landingPulseOpacity))
            let accent = SIMD4<Float>(0.08, 0.48, 0.96, alpha)
            let fill = SIMD4<Float>(0.08, 0.48, 0.96, alpha * 0.14)
            let shadow = SIMD4<Float>(0.08, 0.48, 0.96, alpha * 0.35)
            frame.addSDF(
                SDFRectInstance(
                    rect: simdRect(pulseRect.insetBy(dx: -2.0, dy: -2.0)),
                    fillColor: fill,
                    strokeColor: accent,
                    shadowColor: shadow,
                    cornerRadius: 5.0,
                    strokeWidth: 2.5,
                    shadowBlur: 7.0,
                    shadowOffsetY: 0.0
                )
            )
        }

        let systemHighlight = SIMD4<Float>(0.0, 0.40, 0.80, 96.0 / 255.0)
        if let foldRect = scene.hoverFoldIconRect, !foldRect.isEmpty {
            frame.addSDF(
                SDFRectInstance(
                    rect: simdRect(foldRect),
                    fillColor: systemHighlight,
                    cornerRadius: 2.0
                )
            )
        }
        if let checkRect = scene.hoverCheckRect, !checkRect.isEmpty {
            frame.addSDF(
                SDFRectInstance(
                    rect: simdRect(checkRect),
                    fillColor: systemHighlight,
                    cornerRadius: Float(min(checkRect.width, checkRect.height) * 0.5)
                )
            )
        }
        if let noteRect = scene.hoverNoteRect, !noteRect.isEmpty {
            frame.addSDF(
                SDFRectInstance(
                    rect: simdRect(noteRect),
                    fillColor: SIMD4<Float>(0.0, 0.40, 0.80, 1.0),
                    shapeKind: .noteTriangle
                )
            )
        }

        // Inline editing IME marked underline & caret beam
        if let edit = scene.inlineEdit,
           let editBox = TreeSheetsLayout.box(for: edit.cellPath, in: scene.layoutRoot) {
            if let marked = edit.markedScalarRange, !marked.isEmpty {
                let markedRects = TreeSheetsLayout.selectionHighlightRects(
                    in: editBox,
                    scalarStart: marked.lowerBound,
                    scalarEnd: marked.upperBound,
                    options: scene.options
                )
                let imeColor = SIMD4<Float>(0.95, 0.55, 0.05, 0.95)
                for mr in markedRects {
                    let underlineRect = CGRect(
                        x: mr.minX,
                        y: mr.maxY - 2.0,
                        width: mr.width,
                        height: 2.0
                    )
                    frame.addSDF(
                        SDFRectInstance(
                            rect: simdRect(underlineRect),
                            fillColor: imeColor,
                            cornerRadius: 0.75
                        )
                    )
                }
            }

            if edit.caretVisible {
                let caretIndex = edit.scalarEnd
                let caretRect = TreeSheetsLayout.caretRect(
                    in: editBox,
                    scalarIndex: caretIndex,
                    options: scene.options
                )
                // TreeSheets inline caret matching `sys->cursorcolor` (`upstream/src/grid.h:620`, `text.h:1280`, default 0x00FF00).
                frame.addSDF(
                    SDFRectInstance(
                        rect: simdRect(caretRect),
                        fillColor: rgba(scene.options.cursorColor, alpha: 1.0),
                        cornerRadius: 0.5
                    )
                )
            }
        }

        // Picture resize preview OR selected cell picture resize handles (`PictureResizer.tsx` parity)
        if let preview = scene.picturePreview {
            if let cell = scene.sheet.cell(at: preview.cellPath),
               cell.image >= 0,
               cell.image < scene.sheet.images.count,
               let tex = imageCache.texture(for: scene.sheet.images[cell.image]) {
                frame.addImage(
                    ImageQuadInstance(rect: simdRect(preview.previewRect), cornerRadius: 0.0, opacity: 1.0),
                    texture: tex
                )
            }
            emitPictureResizeHandles(around: preview.previewRect, into: &frame)
        } else if scene.inlineEdit == nil,
                  scene.extraSelections.isEmpty,
                  let sel = scene.sheet.selection,
                  sel.w == 1 && sel.h == 1,
                  let selPath = try? scene.sheet.selectedPath(),
                  let selBox = TreeSheetsLayout.box(for: selPath, in: scene.layoutRoot),
                  let picRect = TreeSheetsLayout.pictureFrame(in: selBox) {
            emitPictureResizeHandles(around: picRect, into: &frame)
        }

        // Drag & drop target indicator
        if let drag = scene.dragIndicator {
            let accent = drag.isCopy
                ? SIMD4<Float>(0.12, 0.72, 0.30, 0.90)
                : SIMD4<Float>(0.08, 0.48, 0.96, 0.90)
            let tint = drag.isCopy
                ? SIMD4<Float>(0.12, 0.72, 0.30, 0.14)
                : SIMD4<Float>(0.08, 0.48, 0.96, 0.14)
            frame.addSDF(
                SDFRectInstance(
                    rect: simdRect(drag.rect),
                    fillColor: tint,
                    strokeColor: accent,
                    shadowColor: SIMD4<Float>(accent.x, accent.y, accent.z, 0.28),
                    cornerRadius: Float(scene.options.roundness),
                    strokeWidth: 2.0,
                    shadowBlur: 4.0,
                    dashOn: drag.isCopy ? 4.0 : 0.0,
                    dashOff: drag.isCopy ? 3.0 : 0.0
                )
            )
        }

        return frame
    }

    // MARK: - Primitive Visual Helpers

    private func emitGridLines(
        for b: LayoutBox,
        options: ViewOptions,
        cullRect: CGRect,
        into frame: inout PreparedFrame
    ) {
        guard let g = b.cell.grid, !b.children.isEmpty else { return }
        let first = b.children[0]
        let last = b.children[b.children.count - 1]
        let right = last.x + last.w
        let bottom = last.y + last.h
        let m = b.gridMargin
        let hasBorder = (b.spacing != 0.0)

        if b.cell.draw != 0 && !b.children.allSatisfy(\.tiny) {
            guard b.cell.draw == 2 && (!b.cell.text.isEmpty || b.cell.image >= 0) && !b.tiny else {
                return
            }
            let sx = b.x + (b.cell.vertical ? 10.0 : b.tw + 6.0)
            let sy = b.y + b.vshift + (b.cell.vertical ? b.th + 4.0 : floor(b.th / 2.0) + 2.0)
            let connectorCol = rgba(0x808080, alpha: 1.0)
            for (idx, child) in b.children.enumerated() where idx % g.cols == 0 && !child.tiny {
                guard child.cell.grid != nil || !child.cell.text.isEmpty || child.cell.image >= 0 else {
                    continue
                }
                let dx = child.x
                let dy = child.y + child.vshift + floor(child.th / 2.0) + 2.0
                let r = min(8.0, abs(dy - sy), max(0.0, dx - sx))
                let signY: Double = (dy > sy) ? 1.0 : ((dy < sy) ? -1.0 : 0.0)
                let vEnd = dy - signY * r

                if abs(vEnd - sy) > 0.01 {
                    frame.addSDF(
                        SDFRectInstance(
                            rect: SIMD4<Float>(Float(sx), Float(sy), Float(sx), Float(vEnd)),
                            strokeColor: connectorCol,
                            strokeWidth: 1.0,
                            shapeKind: .lineSegment,
                            roundCap: true
                        )
                    )
                }

                if r > 0.01 && signY != 0.0 {
                    let segments = 6
                    for seg in 0..<segments {
                        let t0 = Double(seg) / Double(segments)
                        let t1 = Double(seg + 1) / Double(segments)
                        let omt0 = 1.0 - t0
                        let omt1 = 1.0 - t1
                        let x0 = sx + t0 * t0 * r
                        let y0 = dy - omt0 * omt0 * signY * r
                        let x1 = sx + t1 * t1 * r
                        let y1 = dy - omt1 * omt1 * signY * r
                        frame.addSDF(
                            SDFRectInstance(
                                rect: SIMD4<Float>(Float(x0), Float(y0), Float(x1), Float(y1)),
                                strokeColor: connectorCol,
                                strokeWidth: 1.0,
                                shapeKind: .lineSegment,
                                roundCap: true
                            )
                        )
                    }
                }

                let hStart = sx + r
                if abs(dx - hStart) > 0.01 {
                    frame.addSDF(
                        SDFRectInstance(
                            rect: SIMD4<Float>(Float(hStart), Float(dy), Float(dx), Float(dy)),
                            strokeColor: connectorCol,
                            strokeWidth: 1.0,
                            shapeKind: .lineSegment,
                            roundCap: true
                        )
                    )
                }
            }
            return
        }

        let s = hasBorder ? 1 : 0
        let innerColorNative: UInt32 = options.innerBorder
            ? g.border
            : (!options.fast && hasBorder ? 0xe5b7b0 : 0xf2dcd8)
        let innerColor = rgba(innerColorNative, alpha: 1.0)
        let dashOn: Float = (!options.fast && hasBorder) ? 1.0 : 0.0
        let dashOff: Float = (!options.fast && hasBorder) ? 3.0 : 0.0
        // `upstream/src/grid.h:312-316`: draw solid white grid lines beneath dashed inner lines on non-white parent cells for contrast.
        let needsWhiteUnderlay = (!options.fast && hasBorder && b.cell.background != 0xffffff)
        let whiteUnderlay = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)

        if s <= g.cols - s {
            let y1 = first.y - m - Double(s)
            let y2 = bottom + m + Double(s)
            if y2 >= Double(cullRect.minY) && y1 <= Double(cullRect.maxY) {
                let clampedY1 = max(y1, Double(cullRect.minY) - 8.0)
                let clampedY2 = min(y2, Double(cullRect.maxY) + 8.0)
                let lineCount = (g.cols - s) - s + 1
                let lineXAt: (Int) -> Double = { idx in
                    let col = s + idx
                    return (col == g.cols ? right : b.children[col].x - 1.0) + 0.5
                }
                let idxRange: Range<Int> = (lineCount >= 24)
                    ? Self.overlappingIndexRange(
                        count: lineCount,
                        lo: Double(cullRect.minX) - 2.0,
                        hi: Double(cullRect.maxX) + 2.0,
                        minAt: lineXAt,
                        maxAt: lineXAt
                    )
                    : (0..<lineCount)
                for idx in idxRange {
                    let at = lineXAt(idx)
                    guard at >= Double(cullRect.minX) - 2.0 && at <= Double(cullRect.maxX) + 2.0 else {
                        continue
                    }
                    let segY1: Double
                    if dashOn > 0.0 && clampedY1 > y1 {
                        let period = Double(dashOn + dashOff)
                        let steps = floor((clampedY1 - y1) / period)
                        segY1 = y1 + steps * period
                    } else {
                        segY1 = clampedY1
                    }
                    if needsWhiteUnderlay {
                        frame.addSDF(
                            SDFRectInstance(
                                rect: SIMD4<Float>(Float(at), Float(segY1), Float(at), Float(clampedY2)),
                                strokeColor: whiteUnderlay,
                                strokeWidth: 1.0,
                                shapeKind: .lineSegment
                            )
                        )
                    }
                    frame.addSDF(
                        SDFRectInstance(
                            rect: SIMD4<Float>(Float(at), Float(segY1), Float(at), Float(clampedY2)),
                            strokeColor: innerColor,
                            strokeWidth: 1.0,
                            dashOn: dashOn,
                            dashOff: dashOff,
                            shapeKind: .lineSegment
                        )
                    )
                }
            }
        }

        if s <= g.rows - s {
            let x1 = first.x - m - Double(s)
            let x2 = right + m + Double(s)
            if x2 >= Double(cullRect.minX) && x1 <= Double(cullRect.maxX) {
                let clampedX1 = max(x1, Double(cullRect.minX) - 8.0)
                let clampedX2 = min(x2, Double(cullRect.maxX) + 8.0)
                let lineCount = (g.rows - s) - s + 1
                let lineYAt: (Int) -> Double = { idx in
                    let row = s + idx
                    return (row == g.rows ? bottom : b.children[row * g.cols].y - 1.0) + 0.5
                }
                let idxRange: Range<Int> = (lineCount >= 24)
                    ? Self.overlappingIndexRange(
                        count: lineCount,
                        lo: Double(cullRect.minY) - 2.0,
                        hi: Double(cullRect.maxY) + 2.0,
                        minAt: lineYAt,
                        maxAt: lineYAt
                    )
                    : (0..<lineCount)
                for idx in idxRange {
                    let at = lineYAt(idx)
                    guard at >= Double(cullRect.minY) - 2.0 && at <= Double(cullRect.maxY) + 2.0 else {
                        continue
                    }
                    let segX1: Double
                    if dashOn > 0.0 && clampedX1 > x1 {
                        let period = Double(dashOn + dashOff)
                        let steps = floor((clampedX1 - x1) / period)
                        segX1 = x1 + steps * period
                    } else {
                        segX1 = clampedX1
                    }
                    if needsWhiteUnderlay {
                        frame.addSDF(
                            SDFRectInstance(
                                rect: SIMD4<Float>(Float(segX1), Float(at), Float(clampedX2), Float(at)),
                                strokeColor: whiteUnderlay,
                                strokeWidth: 1.0,
                                shapeKind: .lineSegment
                            )
                        )
                    }
                    frame.addSDF(
                        SDFRectInstance(
                            rect: SIMD4<Float>(Float(segX1), Float(at), Float(clampedX2), Float(at)),
                            strokeColor: innerColor,
                            strokeWidth: 1.0,
                            dashOn: dashOn,
                            dashOff: dashOff,
                            shapeKind: .lineSegment
                        )
                    )
                }
            }
        }

        let thickness = max(0.0, b.spacing - 1.0)
        if thickness > 0.0 {
            let half = thickness * 0.5
            let gx = first.x - m - 1.0
            let gy = first.y - m - 1.0
            let bx = gx + 1.0 - half
            let by = gy + 1.0 - half
            let bw = right - gx + m + thickness - 1.0
            let bh = bottom - gy + m + thickness - 1.0
            frame.addSDF(
                SDFRectInstance(
                    rect: SIMD4<Float>(Float(bx), Float(by), Float(bw), Float(bh)),
                    fillColor: .zero,
                    strokeColor: rgba(g.border, alpha: 1.0),
                    cornerRadius: Float(options.roundness + half),
                    strokeWidth: Float(thickness)
                )
            )
        }
    }

    private func emitFoldBadge(in rect: CGRect, into frame: inout PreparedFrame) {
        let u = Double(min(rect.width, rect.height)) / 16.0
        let ox = Double(rect.minX)
        let oy = Double(rect.minY)
        let darkBorder = rgba(0x2e2e2e, alpha: 1.0)
        let whiteFill = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
        let innerFill = rgba(0x505050, alpha: 1.0)

        // Seamless 3-layer cross matching fold.svg (viewBox 0 0 16 16)
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(Float(ox + 1.0 * u), Float(oy + 4.0 * u), Float(14.0 * u), Float(8.0 * u)),
            fillColor: darkBorder,
            cornerRadius: Float(0.8 * u)
        ))
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(Float(ox + 4.0 * u), Float(oy + 1.0 * u), Float(8.0 * u), Float(14.0 * u)),
            fillColor: darkBorder,
            cornerRadius: Float(0.8 * u)
        ))
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(Float(ox + 2.0 * u), Float(oy + 5.0 * u), Float(12.0 * u), Float(6.0 * u)),
            fillColor: whiteFill
        ))
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(Float(ox + 5.0 * u), Float(oy + 2.0 * u), Float(6.0 * u), Float(12.0 * u)),
            fillColor: whiteFill
        ))
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(Float(ox + 3.0 * u), Float(oy + 6.0 * u), Float(10.0 * u), Float(4.0 * u)),
            fillColor: innerFill
        ))
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(Float(ox + 6.0 * u), Float(oy + 3.0 * u), Float(4.0 * u), Float(10.0 * u)),
            fillColor: innerFill
        ))
    }

    private func emitCheckbox(for box: LayoutBox, options: ViewOptions, into frame: inout PreparedFrame) {
        guard let line = box.lines.first else { return }
        let glyphW = TreeSheetsLayout.checkGlyphWidth(in: box, options: options)
        let size = max(5.0, floor((box.lineH * 3.0) / 5.0))
        let x = box.x + TreeSheetsLayout.textOffset(in: box, line: line)
        let y = box.y + box.vshift + 2.0
        let left = x + max(0.0, floor((glyphW - size) / 2.0))
        let top = y + floor((box.lineH - size) / 2.0)
        // `upstream/src/text.h:1028-1040`: search match & filter colors apply to checkboxes as well as text.
        let color = TreeSheetsLayout.resolvedCheckboxColor(for: box, searchColor: options.searchColor)
        let checked = (box.cell.text.unicodeScalars.first?.value == 0x2611)

        // Mask underlying ☐/☑ glyph
        frame.addSDF(
            SDFRectInstance(
                rect: SIMD4<Float>(Float(x), Float(y), Float(glyphW), Float(box.lineH + 1.0)),
                fillColor: rgba(box.bg, alpha: 1.0)
            )
        )

        // Analytical SDF circle
        let fg = rgba(color, alpha: 1.0)
        let bg = rgba(box.bg, alpha: 1.0)
        frame.addSDF(
            SDFRectInstance(
                rect: SIMD4<Float>(Float(left), Float(top), Float(size), Float(size)),
                fillColor: checked ? fg : bg,
                strokeColor: fg,
                cornerRadius: Float(size * 0.5),
                strokeWidth: Float(max(1.0, size / 9.0))
            )
        )

        if checked {
            // `upstream/src/text.h:888-892`: tick polyline (0.30, 0.50) -> (0.45, 0.65) -> (0.70, 0.35), stroke max(1, size/6)
            let (r, g, b) = TreeSheetsColor.components(color)
            let lum = Double(r) * 0.2126 + Double(g) * 0.7152 + Double(b) * 0.0722
            let tickCol: SIMD4<Float> = (lum > 127.0)
                ? SIMD4<Float>(0.0, 0.0, 0.0, 1.0)
                : SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
            let p0 = (x: left + size * 0.30, y: top + size * 0.50)
            let p1 = (x: left + size * 0.45, y: top + size * 0.65)
            let p2 = (x: left + size * 0.70, y: top + size * 0.35)
            let strokeW = Float(max(1.0, size / 6.0))
            frame.addSDF(
                SDFRectInstance(
                    rect: SIMD4<Float>(Float(p0.x), Float(p0.y), Float(p1.x), Float(p1.y)),
                    strokeColor: tickCol,
                    strokeWidth: strokeW,
                    shapeKind: .lineSegment,
                    roundCap: true
                )
            )
            frame.addSDF(
                SDFRectInstance(
                    rect: SIMD4<Float>(Float(p1.x), Float(p1.y), Float(p2.x), Float(p2.y)),
                    strokeColor: tickCol,
                    strokeWidth: strokeW,
                    shapeKind: .lineSegment,
                    roundCap: true
                )
            )
        }
    }

    private func emitSelectionMark(
        selection s: GridSelection,
        in root: LayoutBox,
        sheet: Sheet,
        primary: Bool,
        editing: Bool,
        hover: Bool,
        hoverShadow: Bool,
        hoverShadowColor: UInt32,
        into frame: inout PreparedFrame
    ) {
        guard let rect = TreeSheetsLayout.selectionRect(for: s, in: root, sheet: sheet) else { return }

        if s.w == 0 || s.h == 0 {
            guard let parent = TreeSheetsLayout.box(for: s.grid, in: root),
                  let g = parent.cell.grid,
                  !parent.children.isEmpty else {
                return
            }
            let idx = min(max(0, s.y), g.rows - 1) * g.cols + min(max(0, s.x), g.cols - 1)
            guard idx >= 0 && idx < parent.children.count else { return }
            let p = parent.children[idx]
            let vertical = (s.w == 0)
            let at = vertical
                ? (p.x + (s.x == g.cols ? p.w : -1.0 - parent.gap))
                : (p.y + (s.y == g.rows ? p.h : -1.0 - parent.gap))

            // Dashed guide across parent grid
            let x1 = vertical ? at : parent.x
            let y1 = vertical ? parent.y : at
            let x2 = vertical ? at : parent.x + parent.w
            let y2 = vertical ? parent.y + parent.h : at
            frame.addSDF(
                SDFRectInstance(
                    rect: SIMD4<Float>(Float(x1), Float(y1), Float(x2), Float(y2)),
                    strokeColor: rgba(0xc0c0c0, alpha: 1.0),
                    strokeWidth: 1.0,
                    dashOn: 2.0,
                    dashOff: 4.0,
                    shapeKind: .lineSegment
                )
            )

            let expand = hover ? 1.0 : 0.0
            let bx = (vertical ? at - 1.0 : p.x) - expand
            let by = (vertical ? p.y : at - 1.0) - expand
            let bw = (vertical ? 3.0 : p.w) + 2.0 * expand
            let bh = (vertical ? p.h : 3.0) + 2.0 * expand
            let fill = hover
                ? rgba(hoverShadowColor, alpha: 56.0 / 255.0)
                : SIMD4<Float>(0.0, 0.0, 0.0, 1.0)
            frame.addSDF(
                SDFRectInstance(
                    rect: SIMD4<Float>(Float(bx), Float(by), Float(bw), Float(bh)),
                    fillColor: fill
                )
            )
            return
        }

        let x = Double(rect.minX)
        let y = Double(rect.minY)
        let w = Double(rect.width)
        let h = Double(rect.height)

        if hover {
            // `upstream/src/document.h:515-521, 1741-1745`: hover shade uses `sys->hovershadowcolor` at alpha 56/255 over inflated cell rect.
            frame.addSDF(
                SDFRectInstance(
                    rect: SIMD4<Float>(Float(x - 1.0), Float(y - 1.0), Float(w + 2.0), Float(h + 2.0)),
                    fillColor: rgba(hoverShadowColor, alpha: 56.0 / 255.0)
                )
            )
            return
        }

        let black = SIMD4<Float>(0.0, 0.0, 0.0, 1.0)
        // Exact `upstream/src/grid.h:596-625` (`DrawSelect`):
        // - Primary selection (`knob = 1`): 3pt solid frame (2pt while `editing`), with bottom-right corner knob
        //   formed by `(x+w, y+h-2, 3, 5)` + `(x+w-2, y+h-2+2*te, 2, 5-2*te)` (5x5 square with 1pt gap when not editing, L-knob while editing).
        // - Extra selections (`primary == false`, `knob = 0`, `te = 0`): solid 3pt black frame without knob.
        let te: Double = (primary && editing) ? 1.0 : 0.0
        let knob: Double = primary ? 1.0 : 0.0

        // Top bar: (x - 2, y - 2, w + 4, 3 - te)
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(Float(x - 2.0), Float(y - 2.0), Float(w + 4.0), Float(3.0 - te)),
            fillColor: black
        ))
        // Bottom bar: (x - 2, y - 1 + h + te, w + 4 - 5 * knob, 3 - te)
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(Float(x - 2.0), Float(y - 1.0 + h + te), Float(max(0.0, w + 4.0 - 5.0 * knob)), Float(3.0 - te)),
            fillColor: black
        ))
        // Left bar: (x - 2, y + 1 - te, 3 - te, h - 2 + 2 * te)
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(Float(x - 2.0), Float(y + 1.0 - te), Float(3.0 - te), Float(max(0.0, h - 2.0 + 2.0 * te))),
            fillColor: black
        ))
        // Right bar: (x - 1 + w + te, y + 1 - te, 3 - te, h - 2 + 2 * te - (2 + te) * knob)
        frame.addSDF(SDFRectInstance(
            rect: SIMD4<Float>(
                Float(x - 1.0 + w + te),
                Float(y + 1.0 - te),
                Float(3.0 - te),
                Float(max(0.0, h - 2.0 + 2.0 * te - (2.0 + te) * knob))
            ),
            fillColor: black
        ))
        if primary {
            // Bottom-right resize/drag knob (`upstream/src/grid.h:619-623`)
            frame.addSDF(SDFRectInstance(
                rect: SIMD4<Float>(Float(x + w), Float(y + h - 2.0), 3.0, 5.0),
                fillColor: black
            ))
            frame.addSDF(SDFRectInstance(
                rect: SIMD4<Float>(Float(x + w - 2.0), Float(y + h - 2.0 + 2.0 * te), 2.0, Float(5.0 - 2.0 * te)),
                fillColor: black
            ))
        }
    }

    private func emitPictureResizeHandles(around rect: CGRect, into frame: inout PreparedFrame) {
        // Exact 1pt `#36729d` (`rgb(54, 114, 157)`) frame + 6x6 white-filled `#36729d`-bordered handles (`PictureResizer.tsx` & `style.css:206-239`)
        let borderBlue = SIMD4<Float>(54.0 / 255.0, 114.0 / 255.0, 157.0 / 255.0, 1.0)
        frame.addSDF(
            SDFRectInstance(
                rect: simdRect(rect),
                fillColor: .zero,
                strokeColor: borderBlue,
                strokeWidth: 1.0
            )
        )
        let handleW = min(6.0, max(2.0, Double(rect.width)))
        let handleH = min(6.0, max(2.0, Double(rect.height)))
        let halfW = handleW * 0.5
        let halfH = handleH * 0.5
        let white = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)

        for handle in PictureResizeHandle.allCases {
            let center = handle.position(in: rect)
            let hRect = SIMD4<Float>(
                Float(Double(center.x) - halfW),
                Float(Double(center.y) - halfH),
                Float(handleW),
                Float(handleH)
            )
            frame.addSDF(
                SDFRectInstance(
                    rect: hRect,
                    fillColor: white,
                    strokeColor: borderBlue,
                    cornerRadius: 0.0,
                    strokeWidth: 1.0
                )
            )
        }
    }

    @inline(__always)
    private func rgba(_ native: UInt32, alpha: Float) -> SIMD4<Float> {
        let (r, g, b) = TreeSheetsColor.normalizedComponents(native)
        return SIMD4<Float>(r, g, b, alpha)
    }

    @inline(__always)
    private func simdRect(_ r: CGRect) -> SIMD4<Float> {
        SIMD4<Float>(Float(r.origin.x), Float(r.origin.y), Float(r.size.width), Float(r.size.height))
    }
}
