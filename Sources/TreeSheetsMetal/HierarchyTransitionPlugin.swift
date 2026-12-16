import AppKit
import CoreGraphics
import Foundation
import simd
import TreeSheetsCore

// MARK: - TreeSheetsPluginKit: Hierarchy Transition Plugin Architecture

/// Direction of a hierarchy level change (`doc.view` transition).
public enum HierarchyTransitionDirection: String, Codable, Sendable, Equatable {
    case zoomIn
    case zoomOut
    case lateral
}

/// GPU compositing parameters produced by a `HierarchyTransitionPlugin` for a single 120Hz frame.
public struct HierarchyTransitionFrame: Sendable, Equatable {
    /// Progress in `[0, 1]` (linear wall-clock progress).
    public var progress: Double
    /// Eased progress in `[0, 1]`.
    public var easedProgress: Double

    /// Transform applied to the outgoing (previous level) layer in viewport points:
    /// `screenPos = outgoingScale * (srcPos - outgoingPivot) + outgoingPivot + outgoingOffset`
    /// Simplified to affine `(scale, offset)` where `screenPos = scale * srcPos + offset`.
    public var outgoingScale: Float
    public var outgoingOffset: SIMD2<Float>
    public var outgoingOpacity: Float
    /// Subtle backdrop dim (`0 = none`, `1 = full black`) on the outgoing layer to spotlight the hero cell.
    public var outgoingDim: Float

    /// Transform applied to the incoming (new level) layer in viewport points:
    /// `screenPos = incomingScale * dstPos + incomingOffset`.
    public var incomingScale: Float
    public var incomingOffset: SIMD2<Float>
    public var incomingOpacity: Float

    /// Animated focus ring tracing the hero cell from `sourceRect` -> `targetRect` in viewport points.
    public var focusRingRect: CGRect
    public var focusRingOpacity: Float
    public var focusRingCornerRadius: Float
    public var focusRingStrokeWidth: Float

    public init(
        progress: Double,
        easedProgress: Double,
        outgoingScale: Float,
        outgoingOffset: SIMD2<Float>,
        outgoingOpacity: Float,
        outgoingDim: Float,
        incomingScale: Float,
        incomingOffset: SIMD2<Float>,
        incomingOpacity: Float,
        focusRingRect: CGRect,
        focusRingOpacity: Float,
        focusRingCornerRadius: Float = 6.0,
        focusRingStrokeWidth: Float = 2.5
    ) {
        self.progress = progress
        self.easedProgress = easedProgress
        self.outgoingScale = outgoingScale
        self.outgoingOffset = outgoingOffset
        self.outgoingOpacity = outgoingOpacity
        self.outgoingDim = outgoingDim
        self.incomingScale = incomingScale
        self.incomingOffset = incomingOffset
        self.incomingOpacity = incomingOpacity
        self.focusRingRect = focusRingRect
        self.focusRingOpacity = focusRingOpacity
        self.focusRingCornerRadius = focusRingCornerRadius
        self.focusRingStrokeWidth = focusRingStrokeWidth
    }

    public static func identity(viewportSize: CGSize) -> HierarchyTransitionFrame {
        HierarchyTransitionFrame(
            progress: 1.0,
            easedProgress: 1.0,
            outgoingScale: 1.0,
            outgoingOffset: .zero,
            outgoingOpacity: 0.0,
            outgoingDim: 0.0,
            incomingScale: 1.0,
            incomingOffset: .zero,
            incomingOpacity: 1.0,
            focusRingRect: CGRect(origin: .zero, size: viewportSize),
            focusRingOpacity: 0.0
        )
    }
}

/// Extensible plugin protocol for 120Hz Metal GPU hierarchy transitions.
/// Built-in and user/third-party plugins implement this protocol and register with `HierarchyTransitionRegistry`.
public protocol HierarchyTransitionPlugin: Sendable {
    var id: String { get }
    var displayName: String { get }
    var descriptionText: String { get }
    var defaultDuration: TimeInterval { get }
    var respectsReduceMotionByFallingBackToCrossfade: Bool { get }
    /// Optional user/plugin-supplied Metal Shading Language (MSL) source defining a custom fragment shader
    /// for the 120Hz hierarchy transition compositor pass. When `nil`, the built-in compositor shader is used.
    var customFragmentShaderSource: String? { get }
    /// Fragment function entry point inside `customFragmentShaderSource` (default: `"ts_custom_transition_fragment"`).
    var customFragmentFunctionName: String { get }

    func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect: CGRect,
        targetRect: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame
}

public extension HierarchyTransitionPlugin {
    var respectsReduceMotionByFallingBackToCrossfade: Bool { true }
    var customFragmentShaderSource: String? { nil }
    var customFragmentFunctionName: String { "ts_custom_transition_fragment" }
}

// MARK: - Math Helpers for Spatially-Anchored Morphing

private enum TransitionMath {
    static func clamp01(_ x: Double) -> Double {
        max(0.0, min(1.0, x))
    }

    /// Crisp Apple-style ease-out quint/cubic curve (fast launch, silky settle, zero overshoot).
    static func easeOutQuart(_ t: Double) -> Double {
        let u = 1.0 - clamp01(t)
        return 1.0 - u * u * u * u
    }

    static func easeInOutCubic(_ t: Double) -> Double {
        let x = clamp01(t)
        return x < 0.5 ? 4.0 * x * x * x : 1.0 - pow(-2.0 * x + 2.0, 3.0) / 2.0
    }

    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }

    static func lerpRect(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
        CGRect(
            x: lerp(Double(a.origin.x), Double(b.origin.x), t),
            y: lerp(Double(a.origin.y), Double(b.origin.y), t),
            width: max(1.0, lerp(Double(a.width), Double(b.width), t)),
            height: max(1.0, lerp(Double(a.height), Double(b.height), t))
        )
    }

    /// Computes uniform `(scale, offset)` mapping `fromRect` centered onto `toRect`.
    static func rectToRectTransform(
        from baseRect: CGRect,
        to currentRect: CGRect,
        minScale: Double = 0.14,
        maxScale: Double = 4.0
    ) -> (scale: Float, offset: SIMD2<Float>) {
        let bw = max(1.0, Double(baseRect.width))
        let bh = max(1.0, Double(baseRect.height))
        let cw = max(1.0, Double(currentRect.width))
        let ch = max(1.0, Double(currentRect.height))
        let rawScale = min(cw / bw, ch / bh)
        let s = max(minScale, min(maxScale, rawScale))
        let baseCx = Double(baseRect.midX)
        let baseCy = Double(baseRect.midY)
        let curCx = Double(currentRect.midX)
        let curCy = Double(currentRect.midY)
        let ox = curCx - s * baseCx
        let oy = curCy - s * baseCy
        return (Float(s), SIMD2<Float>(Float(ox), Float(oy)))
    }

    /// Computes uniform `(scale, offset)` scaling around a pivot point `(pivot)` while translating
    /// from `fromPivot` to `toPivot`.
    static func pivotScaleTransform(
        scale: Double,
        fromPivot: CGPoint,
        toPivot: CGPoint
    ) -> (scale: Float, offset: SIMD2<Float>) {
        let ox = Double(toPivot.x) - scale * Double(fromPivot.x)
        let oy = Double(toPivot.y) - scale * Double(fromPivot.y)
        return (Float(scale), SIMD2<Float>(Float(ox), Float(oy)))
    }

    static func sanitizedRect(_ rect: CGRect, viewportSize: CGSize) -> CGRect {
        let vw = max(1.0, Double(viewportSize.width))
        let vh = max(1.0, Double(viewportSize.height))
        if rect.isNull || rect.isEmpty || !rect.origin.x.isFinite || !rect.origin.y.isFinite
            || !rect.width.isFinite || !rect.height.isFinite {
            return CGRect(x: vw * 0.25, y: vh * 0.25, width: vw * 0.5, height: vh * 0.5)
        }
        let w = max(12.0, min(vw * 2.5, Double(rect.width)))
        let h = max(12.0, min(vh * 2.5, Double(rect.height)))
        let cx = max(-vw * 0.5, min(vw * 1.5, Double(rect.midX)))
        let cy = max(-vh * 0.5, min(vh * 1.5, Double(rect.midY)))
        return CGRect(x: cx - w * 0.5, y: cy - h * 0.5, width: w, height: h)
    }
}

// MARK: - Built-in Hierarchy Transition Plugins

/// 1. Default plugin: Spatially-anchored Hero Zoom Morph (Keynote Magic Move / macOS App Open feel).
public struct HeroZoomMorphTransitionPlugin: HierarchyTransitionPlugin {
    public static let pluginID = "heroZoom"
    public let id = HeroZoomMorphTransitionPlugin.pluginID
    public let displayName = "Hero Zoom Morph"
    public let descriptionText = "Smoothly morphs between the focused cell and its sub-level so you always feel your spatial location."
    public let defaultDuration: TimeInterval = 0.28

    public init() {}

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame {
        let t = TransitionMath.clamp01(progress)
        let e = TransitionMath.easeOutQuart(t)
        let src = TransitionMath.sanitizedRect(rawSource, viewportSize: viewportSize)
        let dst = TransitionMath.sanitizedRect(rawTarget, viewportSize: viewportSize)
        let focusRect = TransitionMath.lerpRect(src, dst, e)

        switch direction {
        case .zoomIn:
            // Incoming child expands directly out of the cell's exact rect inside its parent -> final destination.
            let incoming = TransitionMath.rectToRectTransform(
                from: dst,
                to: focusRect,
                minScale: 0.16,
                maxScale: 1.0
            )
            // Outgoing parent expands outward around the focused cell while gently dimming and fading.
            let naturalRatio = min(
                max(1.25, Double(dst.width) / max(1.0, Double(src.width))),
                max(1.25, Double(dst.height) / max(1.0, Double(src.height)))
            )
            let cappedMaxScale = min(2.6, naturalRatio)
            let outScale = TransitionMath.lerp(1.0, cappedMaxScale, e)
            let outgoing = TransitionMath.pivotScaleTransform(
                scale: outScale,
                fromPivot: CGPoint(x: src.midX, y: src.midY),
                toPivot: CGPoint(x: focusRect.midX, y: focusRect.midY)
            )
            let outAlpha = Float(1.0 - TransitionMath.clamp01((t - 0.12) / 0.72))
            let inAlpha = Float(TransitionMath.clamp01(0.18 + 0.82 * TransitionMath.clamp01(t / 0.62)))
            let dim = Float(0.16 * e)
            let ringOpacity = Float(sin(Double.pi * t) * 0.82)

            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: outAlpha,
                outgoingDim: dim,
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: inAlpha,
                focusRingRect: focusRect,
                focusRingOpacity: ringOpacity,
                focusRingCornerRadius: Float(TransitionMath.lerp(4.0, 8.0, e)),
                focusRingStrokeWidth: 2.5
            )

        case .zoomOut:
            // Outgoing deep view shrinks directly BACK INTO its exact slot `dst` inside the revealed parent!
            let outgoing = TransitionMath.rectToRectTransform(
                from: src,
                to: focusRect,
                minScale: 0.16,
                maxScale: 1.0
            )
            // Incoming parent settles down from slightly expanded around `dst` to 1.0x.
            let startParentScale = min(1.55, max(1.18, Double(src.width) / max(1.0, Double(dst.width)) * 0.45))
            let inScale = TransitionMath.lerp(startParentScale, 1.0, e)
            let incoming = TransitionMath.pivotScaleTransform(
                scale: inScale,
                fromPivot: CGPoint(x: dst.midX, y: dst.midY),
                toPivot: CGPoint(x: focusRect.midX, y: focusRect.midY)
            )
            let outAlpha = Float(1.0 - TransitionMath.clamp01((t - 0.30) / 0.62))
            let inAlpha = Float(TransitionMath.clamp01(0.25 + 0.75 * TransitionMath.clamp01(t / 0.55)))
            let ringOpacity = Float(sin(Double.pi * t) * 0.90)

            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: outAlpha,
                outgoingDim: 0.0,
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: inAlpha,
                focusRingRect: focusRect,
                focusRingOpacity: ringOpacity,
                focusRingCornerRadius: Float(TransitionMath.lerp(8.0, 4.0, e)),
                focusRingStrokeWidth: 2.5
            )

        case .lateral:
            let center = CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)
            let outgoing = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(1.0, 0.94, e),
                fromPivot: center,
                toPivot: center
            )
            let incoming = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(1.05, 1.0, e),
                fromPivot: center,
                toPivot: center
            )
            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: Float(1.0 - e),
                outgoingDim: Float(0.08 * e),
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: Float(e),
                focusRingRect: dst,
                focusRingOpacity: Float(sin(Double.pi * t) * 0.45),
                focusRingCornerRadius: 6.0,
                focusRingStrokeWidth: 2.0
            )
        }
    }
}

/// 2. Deeper Z-parallax Spatial Depth plugin for dramatic level-dive perception.
public struct SpatialDepthTransitionPlugin: HierarchyTransitionPlugin {
    public static let pluginID = "spatialDepth"
    public let id = SpatialDepthTransitionPlugin.pluginID
    public let displayName = "Spatial Depth"
    public let descriptionText = "Pronounced Z-axis parallax dive with soft backdrop dimming and luminous focus tracing."
    public let defaultDuration: TimeInterval = 0.32

    public init() {}

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame {
        let t = TransitionMath.clamp01(progress)
        let e = TransitionMath.easeOutQuart(t)
        let src = TransitionMath.sanitizedRect(rawSource, viewportSize: viewportSize)
        let dst = TransitionMath.sanitizedRect(rawTarget, viewportSize: viewportSize)
        let focusRect = TransitionMath.lerpRect(src, dst, e)

        switch direction {
        case .zoomIn:
            let incoming = TransitionMath.rectToRectTransform(
                from: dst,
                to: focusRect,
                minScale: 0.12,
                maxScale: 1.0
            )
            let outScale = TransitionMath.lerp(1.0, 3.1, e)
            let outgoing = TransitionMath.pivotScaleTransform(
                scale: outScale,
                fromPivot: CGPoint(x: src.midX, y: src.midY),
                toPivot: CGPoint(x: focusRect.midX, y: focusRect.midY)
            )
            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: Float(1.0 - TransitionMath.clamp01(t / 0.78)),
                outgoingDim: Float(0.28 * e),
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: Float(TransitionMath.clamp01(0.12 + 0.88 * TransitionMath.clamp01(t / 0.58))),
                focusRingRect: focusRect,
                focusRingOpacity: Float(sin(Double.pi * t) * 0.95),
                focusRingCornerRadius: Float(TransitionMath.lerp(4.0, 10.0, e)),
                focusRingStrokeWidth: 3.0
            )

        case .zoomOut:
            let outgoing = TransitionMath.rectToRectTransform(
                from: src,
                to: focusRect,
                minScale: 0.12,
                maxScale: 1.0
            )
            let inScale = TransitionMath.lerp(1.85, 1.0, e)
            let incoming = TransitionMath.pivotScaleTransform(
                scale: inScale,
                fromPivot: CGPoint(x: dst.midX, y: dst.midY),
                toPivot: CGPoint(x: focusRect.midX, y: focusRect.midY)
            )
            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: Float(1.0 - TransitionMath.clamp01((t - 0.25) / 0.65)),
                outgoingDim: 0.0,
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: Float(TransitionMath.clamp01(0.15 + 0.85 * TransitionMath.clamp01(t / 0.52))),
                focusRingRect: focusRect,
                focusRingOpacity: Float(sin(Double.pi * t) * 0.95),
                focusRingCornerRadius: Float(TransitionMath.lerp(10.0, 4.0, e)),
                focusRingStrokeWidth: 3.0
            )

        case .lateral:
            return HeroZoomMorphTransitionPlugin().evaluate(
                progress: t,
                direction: .lateral,
                sourceRect: src,
                targetRect: dst,
                viewportSize: viewportSize
            )
        }
    }
}

/// 3. Minimal-motion Gentle Crossfade plugin (also used automatically when macOS Reduce Motion is active).
public struct CrossfadeTransitionPlugin: HierarchyTransitionPlugin {
    public static let pluginID = "crossfade"
    public let id = CrossfadeTransitionPlugin.pluginID
    public let displayName = "Gentle Crossfade"
    public let descriptionText = "Subtle opacity crossfade with minimal motion."
    public let defaultDuration: TimeInterval = 0.18
    public let respectsReduceMotionByFallingBackToCrossfade: Bool = false

    public init() {}

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame {
        let t = TransitionMath.clamp01(progress)
        let e = TransitionMath.easeInOutCubic(t)
        let center = CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)
        let dst = TransitionMath.sanitizedRect(rawTarget, viewportSize: viewportSize)

        let outScale: Double
        let inScale: Double
        switch direction {
        case .zoomIn:
            outScale = TransitionMath.lerp(1.0, 1.03, e)
            inScale = TransitionMath.lerp(0.97, 1.0, e)
        case .zoomOut:
            outScale = TransitionMath.lerp(1.0, 0.97, e)
            inScale = TransitionMath.lerp(1.03, 1.0, e)
        case .lateral:
            outScale = 1.0
            inScale = 1.0
        }
        let outgoing = TransitionMath.pivotScaleTransform(scale: outScale, fromPivot: center, toPivot: center)
        let incoming = TransitionMath.pivotScaleTransform(scale: inScale, fromPivot: center, toPivot: center)

        return HierarchyTransitionFrame(
            progress: t,
            easedProgress: e,
            outgoingScale: outgoing.scale,
            outgoingOffset: outgoing.offset,
            outgoingOpacity: Float(1.0 - e),
            outgoingDim: 0.0,
            incomingScale: incoming.scale,
            incomingOffset: incoming.offset,
            incomingOpacity: Float(e),
            focusRingRect: dst,
            focusRingOpacity: Float(sin(Double.pi * t) * 0.45),
            focusRingCornerRadius: 5.0,
            focusRingStrokeWidth: 2.0
        )
    }
}

/// 4. Instant (Classic C++ TreeSheets) zero-duration plugin.
public struct InstantTransitionPlugin: HierarchyTransitionPlugin {
    public static let pluginID = "none"
    public let id = InstantTransitionPlugin.pluginID
    public let displayName = "Instant (Classic)"
    public let descriptionText = "Immediate hierarchy switch with no animation, matching classic C++ TreeSheets."
    public let defaultDuration: TimeInterval = 0.0
    public let respectsReduceMotionByFallingBackToCrossfade: Bool = false

    public init() {}

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect: CGRect,
        targetRect: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame {
        HierarchyTransitionFrame.identity(viewportSize: viewportSize)
    }
}

/// 5. Ready-to-use runtime-compiled custom `.metal` fragment shader plugin for third-party / user transitions.
public struct CustomMetalTransitionPlugin: HierarchyTransitionPlugin {
    public let id: String
    public let displayName: String
    public let descriptionText: String
    public let defaultDuration: TimeInterval
    public let respectsReduceMotionByFallingBackToCrossfade: Bool
    public let customFragmentShaderSource: String?
    public let customFragmentFunctionName: String
    public let basePlugin: any HierarchyTransitionPlugin

    public init(
        id: String,
        displayName: String,
        descriptionText: String = "Custom runtime-compiled Metal shader hierarchy transition.",
        defaultDuration: TimeInterval = 0.28,
        respectsReduceMotionByFallingBackToCrossfade: Bool = true,
        fragmentShaderSource: String,
        fragmentFunctionName: String = "ts_custom_transition_fragment",
        basePlugin: any HierarchyTransitionPlugin = HeroZoomMorphTransitionPlugin()
    ) {
        self.id = id
        self.displayName = displayName
        self.descriptionText = descriptionText
        self.defaultDuration = defaultDuration
        self.respectsReduceMotionByFallingBackToCrossfade = respectsReduceMotionByFallingBackToCrossfade
        self.customFragmentShaderSource = fragmentShaderSource
        self.customFragmentFunctionName = fragmentFunctionName
        self.basePlugin = basePlugin
    }

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect: CGRect,
        targetRect: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame {
        basePlugin.evaluate(
            progress: progress,
            direction: direction,
            sourceRect: sourceRect,
            targetRect: targetRect,
            viewportSize: viewportSize
        )
    }
}

// MARK: - Extensible Plugin Registry

/// Thread-safe plugin registry for hierarchy transition animations.
public final class HierarchyTransitionRegistry: @unchecked Sendable {
    public static let shared = HierarchyTransitionRegistry()

    private let lock = NSLock()
    private var orderedIDs: [String] = []
    private var pluginsByID: [String: any HierarchyTransitionPlugin] = [:]

    public init() {
        register(HeroZoomMorphTransitionPlugin())
        register(SpatialDepthTransitionPlugin())
        register(CrossfadeTransitionPlugin())
        register(InstantTransitionPlugin())
    }

    public func register(_ plugin: any HierarchyTransitionPlugin) {
        lock.lock()
        defer { lock.unlock() }
        if pluginsByID[plugin.id] == nil {
            orderedIDs.append(plugin.id)
        }
        pluginsByID[plugin.id] = plugin
    }

    public func unregister(id: String) {
        lock.lock()
        defer { lock.unlock() }
        pluginsByID.removeValue(forKey: id)
        orderedIDs.removeAll { $0 == id }
    }

    public var allPlugins: [any HierarchyTransitionPlugin] {
        lock.lock()
        defer { lock.unlock() }
        return orderedIDs.compactMap { pluginsByID[$0] }
    }

    public func plugin(for id: String) -> any HierarchyTransitionPlugin {
        lock.lock()
        defer { lock.unlock() }
        return pluginsByID[id] ?? HeroZoomMorphTransitionPlugin()
    }

    /// Resolves the active plugin honoring macOS "Reduce Motion" accessibility preference when appropriate.
    public func resolvedPlugin(
        for id: String,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) -> any HierarchyTransitionPlugin {
        let base = plugin(for: id)
        if reduceMotion && base.respectsReduceMotionByFallingBackToCrossfade {
            return plugin(for: CrossfadeTransitionPlugin.pluginID)
        }
        return base
    }
}
