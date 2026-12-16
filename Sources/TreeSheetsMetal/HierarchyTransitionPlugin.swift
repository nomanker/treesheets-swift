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

/// Configurable duration multiplier presets for 120Hz hierarchy transitions.
/// Semantics: `effectiveDuration = plugin.defaultDuration * durationScale`,
/// where values `< 1.0` run faster (shorter duration) and values `> 1.0` run slower (cinematic).
public enum HierarchyTransitionSpeedPreset: String, CaseIterable, Sendable, Equatable {
    case fast
    case smooth
    case cinematic

    public static let minDurationScale: Double = 0.4
    public static let maxDurationScale: Double = 2.5
    public static let defaultDurationScale: Double = 1.0

    public var durationScale: Double {
        switch self {
        case .fast: return 0.65
        case .smooth: return 1.0
        case .cinematic: return 1.45
        }
    }

    public var labelKey: String {
        switch self {
        case .fast: return "Fast"
        case .smooth: return "Smooth"
        case .cinematic: return "Cinematic"
        }
    }

    public static func clampDurationScale(_ raw: Double) -> Double {
        guard raw.isFinite else { return defaultDurationScale }
        return max(minDurationScale, min(maxDurationScale, raw))
    }

    public static func nearest(to scale: Double) -> HierarchyTransitionSpeedPreset {
        let clamped = clampDurationScale(scale)
        var best: HierarchyTransitionSpeedPreset = .smooth
        var bestDistance = abs(clamped - best.durationScale)
        for preset in Self.allCases {
            let d = abs(clamped - preset.durationScale)
            if d < bestDistance {
                best = preset
                bestDistance = d
            }
        }
        return best
    }
}

/// Parameters driving the 120Hz Metal GPU split-surroundings ("Spatial Gather & Disperse") shader:
/// surrounding sibling cells physically push outward & softly blur on Zoom In, and glide inward
/// from all four sides to embrace the exited cell on Zoom Out.
public struct SpatialGatherParameters: Sendable, Equatable {
    /// `0.0` = parent intact (neighbors snugly touching `parentHeroRect`);
    /// `1.0` = neighbors fully dispersed/dissolved and child filling `childContentRect`.
    public var disperse: Float
    /// Hero cell rectangle inside the parent viewport (viewport points).
    public var parentHeroRect: CGRect
    /// Expanded sub-level content rectangle inside the child viewport (viewport points).
    public var childContentRect: CGRect
    /// Current animated rectangle of the elevated hero card (viewport points).
    public var heroBoxRect: CGRect
    /// Breathing gap (viewport points) pushed between `heroBoxRect` and the 4 surrounding neighbor edges.
    public var neighborGap: Float
    /// Extra outward spread scale applied to surrounding neighbor cells as they push away / gather in.
    public var neighborSpreadScale: Float
    /// Soft circular Gaussian blur radius (viewport points) on surrounding neighbor cells.
    public var neighborBlurRadius: Float
    /// Opacity (`0...1`) of surrounding neighbor cells.
    public var neighborOpacity: Float
    /// Cross-morph mix (`0` = parent hero cell, `1` = expanded child level) inside `heroBoxRect`.
    public var heroChildMix: Float
    /// Soft elevation drop-shadow opacity (`0...1`) cast by `heroBoxRect`.
    public var cardShadowOpacity: Float
    /// Corner radius (viewport points) of the elevated `heroBoxRect` card.
    public var cardCornerRadius: Float

    public init(
        disperse: Float,
        parentHeroRect: CGRect,
        childContentRect: CGRect,
        heroBoxRect: CGRect,
        neighborGap: Float,
        neighborSpreadScale: Float,
        neighborBlurRadius: Float,
        neighborOpacity: Float,
        heroChildMix: Float,
        cardShadowOpacity: Float,
        cardCornerRadius: Float
    ) {
        self.disperse = disperse
        self.parentHeroRect = parentHeroRect
        self.childContentRect = childContentRect
        self.heroBoxRect = heroBoxRect
        self.neighborGap = neighborGap
        self.neighborSpreadScale = neighborSpreadScale
        self.neighborBlurRadius = neighborBlurRadius
        self.neighborOpacity = neighborOpacity
        self.heroChildMix = heroChildMix
        self.cardShadowOpacity = cardShadowOpacity
        self.cardCornerRadius = cardCornerRadius
    }
}

/// GPU parameters for unified continuous physical camera zoom (`SmoothCameraZoomTransitionPlugin`, 方案 A).
/// Clips the smaller child-level texture cleanly to its actual `childContentRect` during mid-flight so its
/// white viewport margins never mask surrounding parent cells, while blending smoothly to `1.0` at endpoints
/// for exact 1:1 pixel identity.
public struct SmoothCameraZoomParameters: Sendable, Equatable {
    /// Content bounding rectangle of the child subgrid inside the child-level viewport (viewport points).
    public var childContentRect: CGRect
    /// Blend (`0...1`) releasing the `childContentRect` clip right at endpoints (`t = 0` Zoom Out / `t = 1` Zoom In)
    /// so boundary frames preserve 100% pixel-identical viewport identity.
    public var unclippedChildMix: Float

    public init(childContentRect: CGRect, unclippedChildMix: Float) {
        self.childContentRect = childContentRect
        self.unclippedChildMix = unclippedChildMix
    }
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

    /// Optional split-surroundings parameters enabling true neighbor-cell dispersion/gathering on GPU.
    public var spatialGather: SpatialGatherParameters?
    /// Optional unified physical camera-zoom parameters (`SmoothCameraZoomTransitionPlugin`).
    public var smoothCameraZoom: SmoothCameraZoomParameters?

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
        focusRingStrokeWidth: Float = 2.5,
        spatialGather: SpatialGatherParameters? = nil,
        smoothCameraZoom: SmoothCameraZoomParameters? = nil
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
        self.spatialGather = spatialGather
        self.smoothCameraZoom = smoothCameraZoom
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

    /// Optional directional-aware evaluation for `.lateral` transitions between sibling subgrids.
    /// Default extension forwards to the 5-argument `evaluate(...)` so existing and third-party plugins remain 100% compatible.
    func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect: CGRect,
        targetRect: CGRect,
        viewportSize: CGSize,
        lateralDirection: SIMD2<Float>
    ) -> HierarchyTransitionFrame
}

public extension HierarchyTransitionPlugin {
    var respectsReduceMotionByFallingBackToCrossfade: Bool { true }
    var customFragmentShaderSource: String? { nil }
    var customFragmentFunctionName: String { "ts_custom_transition_fragment" }

    func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect: CGRect,
        targetRect: CGRect,
        viewportSize: CGSize,
        lateralDirection: SIMD2<Float>
    ) -> HierarchyTransitionFrame {
        evaluate(
            progress: progress,
            direction: direction,
            sourceRect: sourceRect,
            targetRect: targetRect,
            viewportSize: viewportSize
        )
    }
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

    /// Analytical critically-damped physical spring normalized to exact `[0, 1]` with zero overshoot.
    /// Produces gentle launch acceleration (`f'(0) == 0`) followed by a silky 120Hz exponential settle.
    static func criticallyDampedSpring(_ t: Double, omega: Double = 6.2) -> Double {
        let x = clamp01(t)
        let norm = 1.0 - (1.0 + omega) * exp(-omega)
        guard norm > 1e-6 else { return x }
        let raw = 1.0 - (1.0 + omega * x) * exp(-omega * x)
        return clamp01(raw / norm)
    }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        guard edge1 > edge0 else { return x >= edge1 ? 1.0 : 0.0 }
        let u = clamp01((x - edge0) / (edge1 - edge0))
        return u * u * (3.0 - 2.0 * u)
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

    /// Evaluates a directional 120Hz lateral slide-morph between sibling views along `lateralDirection`:
    /// - Outgoing glides opposite `lateralDirection` (`0 -> -slideOffset`), scaling `1.0 -> 0.94` & fading out.
    /// - Incoming glides in from `+lateralDirection` (`+slideOffset -> 0`), scaling `0.94 -> 1.0` & fading in.
    /// - Uses critically-damped spring (`ω = 6.2`) with exact zero-jump boundary identity at `t = 0` and `t = 1`.
    static func evaluateDirectionalLateral(
        progress: Double,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize,
        lateralDirection: SIMD2<Float>
    ) -> HierarchyTransitionFrame {
        let t = clamp01(progress)
        let s = criticallyDampedSpring(t, omega: 6.2)
        let dst = sanitizedRect(rawTarget, viewportSize: viewportSize)
        let vpW = max(1.0, Double(viewportSize.width))
        let vpH = max(1.0, Double(viewportSize.height))
        let center = CGPoint(x: vpW * 0.5, y: vpH * 0.5)

        let rawLen = simd_length(lateralDirection)
        guard rawLen.isFinite && rawLen > 0.01 else {
            return evaluateCenteredLateralCrossfade(progress: t, targetRect: dst, viewportSize: viewportSize)
        }
        let dir = lateralDirection / rawLen
        guard dir.x.isFinite && dir.y.isFinite else {
            return evaluateCenteredLateralCrossfade(progress: t, targetRect: dst, viewportSize: viewportSize)
        }

        // Slide travel is 18% of viewport along the sibling vector (always exceeding the 3% center shift from 0.94 scale
        // so outgoingOffset and incomingOffset strictly oppose each other in sign throughout 0 < t < 1).
        let slideX = max(48.0, vpW * 0.18)
        let slideY = max(40.0, vpH * 0.18)

        let outScale = lerp(1.0, 0.94, s)
        let outPivot = CGPoint(
            x: center.x - Double(dir.x) * slideX * s,
            y: center.y - Double(dir.y) * slideY * s
        )
        let outgoing = pivotScaleTransform(scale: outScale, fromPivot: center, toPivot: outPivot)

        let inScale = lerp(0.94, 1.0, s)
        let inPivot = CGPoint(
            x: center.x + Double(dir.x) * slideX * (1.0 - s),
            y: center.y + Double(dir.y) * slideY * (1.0 - s)
        )
        let incoming = pivotScaleTransform(scale: inScale, fromPivot: center, toPivot: inPivot)

        let outOpacity: Float = (t <= 0.0) ? 1.0 : ((t >= 1.0) ? 0.0 : Float(1.0 - smoothstep(0.0, 0.92, t)))
        let inOpacity: Float = (t <= 0.0) ? 0.0 : ((t >= 1.0) ? 1.0 : Float(smoothstep(0.0, 0.78, t)))
        let ringOpacity: Float = (t <= 0.0 || t >= 1.0) ? 0.0 : Float(sin(Double.pi * t) * 0.42)

        return HierarchyTransitionFrame(
            progress: t,
            easedProgress: s,
            outgoingScale: outgoing.scale,
            outgoingOffset: outgoing.offset,
            outgoingOpacity: outOpacity,
            outgoingDim: Float(0.08 * s),
            incomingScale: incoming.scale,
            incomingOffset: incoming.offset,
            incomingOpacity: inOpacity,
            focusRingRect: dst,
            focusRingOpacity: ringOpacity,
            focusRingCornerRadius: 6.0,
            focusRingStrokeWidth: 2.0
        )
    }

    static func evaluateCenteredLateralCrossfade(
        progress: Double,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame {
        let t = clamp01(progress)
        let e = easeOutQuart(t)
        let dst = sanitizedRect(rawTarget, viewportSize: viewportSize)
        let center = CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)
        let outgoing = pivotScaleTransform(
            scale: lerp(1.0, 0.94, e),
            fromPivot: center,
            toPivot: center
        )
        let incoming = pivotScaleTransform(
            scale: lerp(1.05, 1.0, e),
            fromPivot: center,
            toPivot: center
        )
        let ringOpacity: Float = (t <= 0.0 || t >= 1.0) ? 0.0 : Float(sin(Double.pi * t) * 0.45)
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
            focusRingOpacity: ringOpacity,
            focusRingCornerRadius: 6.0,
            focusRingStrokeWidth: 2.0
        )
    }
}

// MARK: - Built-in Hierarchy Transition Plugins

/// 0. Default plugin (User-Confirmed 方案 A): 120Hz Metal GPU Smooth Continuous Camera Zoom.
/// - Moves the entire sheet like ONE cohesive physical paper surface using logarithmic camera zoom:
///   outgoing and incoming layers stay locked 1:1 in both scale (`pow(ratio, e)`) and center pivot.
/// - Zoom In: camera glides smoothly directly into the selected cell while surrounding cells naturally
///   slide off all 4 viewport edges; crisp high-res child content dissolves cleanly inside the cell rect.
/// - Zoom Out: camera glides smoothly back out while surrounding parent cells slide cleanly inward from
///   all 4 edges and the exited subgrid dissolves seamlessly straight onto its normal selection frame.
/// - Zero split-cutout seams, zero blur, zero gray dim wash, zero blue focus ring, zero landing pulse.
public struct SmoothCameraZoomTransitionPlugin: HierarchyTransitionPlugin {
    public static let pluginID = "smoothCameraZoom"
    public let id = SmoothCameraZoomTransitionPlugin.pluginID
    public let displayName = "Smooth Camera Zoom"
    public let descriptionText = "Continuous physical camera zoom across the sheet with zero seams, blur, or extra overlay."
    public let defaultDuration: TimeInterval = 0.48

    public init() {}

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let u = TransitionMath.clamp01((x - edge0) / max(1e-6, edge1 - edge0))
        return u * u * (3.0 - 2.0 * u)
    }

    /// Silky camera ease curve: gentle unmistakable launch, smooth peak velocity across the middle,
    /// and a long feathered settle (avoids the overly front-loaded snap of high-omega springs).
    private static func smoothCameraEase(_ t: Double) -> Double {
        let x = TransitionMath.clamp01(t)
        let easeInOut = x < 0.5
            ? 4.0 * x * x * x
            : 1.0 - pow(-2.0 * x + 2.0, 3.0) * 0.5
        let easeOut = 1.0 - pow(1.0 - x, 3.0)
        return 0.72 * easeInOut + 0.28 * easeOut
    }

    /// Computes a smooth, aspect-safe camera magnification ratio even when a tall/wide cell extends
    /// past the viewport and `targetRect` is viewport-clipped.
    private static func cameraRatio(small: CGRect, large: CGRect) -> Double {
        let wRatio = Double(large.width) / max(1.0, Double(small.width))
        let hRatio = Double(large.height) / max(1.0, Double(small.height))
        let rawRatio: Double
        if wRatio >= 1.0 && hRatio >= 1.0 {
            rawRatio = min(wRatio, hRatio)
        } else {
            rawRatio = max(wRatio, hRatio)
        }
        return min(6.0, max(1.45, rawRatio))
    }

    /// Uses the visible on-screen portion of a rect for the camera pivot when a tall/wide cell
    /// overflows the viewport, while preserving exact center for all in-viewport cells.
    private static func visiblePivot(of rect: CGRect, in viewportSize: CGSize) -> CGPoint {
        let vpRect = CGRect(origin: .zero, size: viewportSize)
        let clipped = rect.intersection(vpRect)
        if !clipped.isNull && clipped.width >= 24.0 && clipped.height >= 24.0 {
            return CGPoint(x: clipped.midX, y: clipped.midY)
        }
        return CGPoint(x: rect.midX, y: rect.midY)
    }

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame {
        let t = TransitionMath.clamp01(progress)
        let e = Self.smoothCameraEase(t)
        let src = TransitionMath.sanitizedRect(rawSource, viewportSize: viewportSize)
        let dst = TransitionMath.sanitizedRect(rawTarget, viewportSize: viewportSize)

        switch direction {
        case .zoomIn:
            let srcCenter = Self.visiblePivot(of: src, in: viewportSize)
            let dstCenter = Self.visiblePivot(of: dst, in: viewportSize)
            let ratio = Self.cameraRatio(small: src, large: dst)

            // Exact logarithmic camera scale locked 1:1 between outgoing parent & incoming child.
            let outScale = pow(ratio, e)
            let inScale = outScale / ratio
            let pivot = CGPoint(
                x: TransitionMath.lerp(Double(srcCenter.x), Double(dstCenter.x), e),
                y: TransitionMath.lerp(Double(srcCenter.y), Double(dstCenter.y), e)
            )
            let outgoing = TransitionMath.pivotScaleTransform(scale: outScale, fromPivot: srcCenter, toPivot: pivot)
            let incoming = TransitionMath.pivotScaleTransform(scale: inScale, fromPivot: dstCenter, toPivot: pivot)

            // Crisp non-dipping cross-dissolve:
            // - Parent stays 100% opaque while gliding toward the camera, then fades cleanly as child completes.
            // - Child dissolves cleanly in inside `dst` (clipped so white margins never cover parent neighbors).
            let outOpacity: Float = (t >= 1.0) ? 0.0 : Float(1.0 - Self.smoothstep(0.62, 0.98, e))
            let inOpacity: Float = (t <= 0.0) ? 0.0 : (t >= 1.0 ? 1.0 : Float(Self.smoothstep(0.14, 0.72, e)))
            let unclippedMix: Float = (t >= 1.0) ? 1.0 : Float(Self.smoothstep(0.88, 1.0, e))

            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: outOpacity,
                outgoingDim: 0.0,
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: inOpacity,
                focusRingRect: TransitionMath.lerpRect(src, dst, e),
                focusRingOpacity: 0.0,
                focusRingCornerRadius: 0.0,
                focusRingStrokeWidth: 0.0,
                spatialGather: nil,
                smoothCameraZoom: SmoothCameraZoomParameters(
                    childContentRect: dst,
                    unclippedChildMix: unclippedMix
                )
            )

        case .zoomOut:
            let srcCenter = Self.visiblePivot(of: src, in: viewportSize)
            let dstCenter = Self.visiblePivot(of: dst, in: viewportSize)
            let ratio = Self.cameraRatio(small: dst, large: src)

            // Exact inverse logarithmic camera pull-back:
            // - Parent (`incoming`) pulls smoothly from `ratio` -> `1.0`, gliding all surrounding cells in from 4 edges.
            // - Exited child (`outgoing`) shrinks locked 1:1 from `1.0` -> `1/ratio` directly into its parent cell slot.
            let inScale = pow(ratio, 1.0 - e)
            let outScale = inScale / ratio
            let pivot = CGPoint(
                x: TransitionMath.lerp(Double(srcCenter.x), Double(dstCenter.x), e),
                y: TransitionMath.lerp(Double(srcCenter.y), Double(dstCenter.y), e)
            )
            let outgoing = TransitionMath.pivotScaleTransform(scale: outScale, fromPivot: srcCenter, toPivot: pivot)
            let incoming = TransitionMath.pivotScaleTransform(scale: inScale, fromPivot: dstCenter, toPivot: pivot)

            let inOpacity: Float = (t <= 0.0) ? 0.0 : Float(Self.smoothstep(0.0, 0.28, e))
            let outOpacity: Float = (t <= 0.0) ? 1.0 : (t >= 1.0 ? 0.0 : Float(1.0 - Self.smoothstep(0.24, 0.86, e)))
            let unclippedMix: Float = (t <= 0.0) ? 1.0 : Float(1.0 - Self.smoothstep(0.0, 0.14, e))

            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: outOpacity,
                outgoingDim: 0.0,
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: inOpacity,
                focusRingRect: TransitionMath.lerpRect(src, dst, e),
                focusRingOpacity: 0.0,
                focusRingCornerRadius: 0.0,
                focusRingStrokeWidth: 0.0,
                spatialGather: nil,
                smoothCameraZoom: SmoothCameraZoomParameters(
                    childContentRect: src,
                    unclippedChildMix: unclippedMix
                )
            )

        case .lateral:
            var frame = TransitionMath.evaluateCenteredLateralCrossfade(
                progress: t,
                targetRect: dst,
                viewportSize: viewportSize
            )
            frame.outgoingDim = 0.0
            frame.focusRingOpacity = 0.0
            return frame
        }
    }

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize,
        lateralDirection: SIMD2<Float>
    ) -> HierarchyTransitionFrame {
        if direction == .lateral && simd_length(lateralDirection) > 0.01 {
            var frame = TransitionMath.evaluateDirectionalLateral(
                progress: progress,
                targetRect: rawTarget,
                viewportSize: viewportSize,
                lateralDirection: lateralDirection
            )
            frame.outgoingDim = 0.0
            frame.focusRingOpacity = 0.0
            return frame
        }
        return evaluate(
            progress: progress,
            direction: direction,
            sourceRect: rawSource,
            targetRect: rawTarget,
            viewportSize: viewportSize
        )
    }
}

/// 1. 120Hz Metal GPU Spatial Gather & Disperse.
/// - Zoom In: surrounding neighbor cells physically push outward in all directions, softly blur, and dissolve
///   while the focused cell lifts cleanly off the sheet and expands seamlessly into its sub-level.
/// - Zoom Out: the sub-level shrinks cleanly back into its exact slot while all surrounding neighbor cells
///   glide inward from the edges of the viewport, sharpening into crisp focus to embrace the exited cell.
public struct SpatialGatherTransitionPlugin: HierarchyTransitionPlugin {
    public static let pluginID = "spatialGather"
    public let id = SpatialGatherTransitionPlugin.pluginID
    public let displayName = "Spatial Gather & Disperse"
    public let descriptionText = "Surrounding cells smoothly disperse outward on zoom in and gather inward around your cell on zoom out."
    public let defaultDuration: TimeInterval = 0.40

    public init() {}

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame {
        let t = TransitionMath.clamp01(progress)
        let s = TransitionMath.criticallyDampedSpring(t, omega: 6.2)
        let src = TransitionMath.sanitizedRect(rawSource, viewportSize: viewportSize)
        let dst = TransitionMath.sanitizedRect(rawTarget, viewportSize: viewportSize)
        let heroBox = TransitionMath.lerpRect(src, dst, s)

        switch direction {
        case .zoomIn:
            let disperse = s
            let neighborGap = Float(44.0 * pow(disperse, 0.82))
            let neighborSpreadScale = Float(0.24 * disperse)
            let neighborBlurRadius = Float(7.5 * TransitionMath.smoothstep(0.0, 0.72, disperse))
            let neighborOpacity = Float(1.0 - TransitionMath.smoothstep(0.06, 0.80, disperse))
            let heroChildMix = Float(TransitionMath.smoothstep(0.08, 0.54, t))
            let cardShadowOpacity = Float(sin(Double.pi * s) * 0.24)
            let cardCornerRadius = Float(10.0 * pow(max(0.0, sin(Double.pi * s)), 0.65))
            let ringOpacity = Float(sin(Double.pi * t) * 0.62)

            let incoming = TransitionMath.rectToRectTransform(from: dst, to: heroBox, minScale: 0.14, maxScale: 1.0)
            let outgoing = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(1.0, 1.45, disperse),
                fromPivot: CGPoint(x: src.midX, y: src.midY),
                toPivot: CGPoint(x: heroBox.midX, y: heroBox.midY)
            )
            let gather = SpatialGatherParameters(
                disperse: Float(disperse),
                parentHeroRect: src,
                childContentRect: dst,
                heroBoxRect: heroBox,
                neighborGap: neighborGap,
                neighborSpreadScale: neighborSpreadScale,
                neighborBlurRadius: neighborBlurRadius,
                neighborOpacity: neighborOpacity,
                heroChildMix: heroChildMix,
                cardShadowOpacity: cardShadowOpacity,
                cardCornerRadius: cardCornerRadius
            )
            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: s,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: neighborOpacity,
                outgoingDim: Float(0.14 * disperse),
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: Float(TransitionMath.smoothstep(0.0, 0.45, t)),
                focusRingRect: heroBox,
                focusRingOpacity: ringOpacity,
                focusRingCornerRadius: cardCornerRadius,
                focusRingStrokeWidth: 2.0,
                spatialGather: gather
            )

        case .zoomOut:
            let disperse = 1.0 - s
            let neighborGap = Float(50.0 * pow(disperse, 0.84))
            let neighborSpreadScale = Float(0.28 * disperse)
            let neighborBlurRadius = Float(7.0 * TransitionMath.smoothstep(0.0, 0.86, disperse))
            // Surrounding neighbors fade in early so the user clearly watches them sweep inward across the whole motion!
            let neighborOpacity = Float(TransitionMath.smoothstep(0.02, 0.60, s))
            let heroChildMix = Float(1.0 - TransitionMath.smoothstep(0.50, 0.94, t))
            let cardShadowOpacity = Float(sin(Double.pi * s) * 0.24)
            let cardCornerRadius = Float(10.0 * pow(max(0.0, sin(Double.pi * s)), 0.65))
            let ringOpacity = Float(sin(Double.pi * t) * 0.72)

            let outgoing = TransitionMath.rectToRectTransform(from: src, to: heroBox, minScale: 0.14, maxScale: 1.0)
            let incoming = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(1.38, 1.0, s),
                fromPivot: CGPoint(x: dst.midX, y: dst.midY),
                toPivot: CGPoint(x: heroBox.midX, y: heroBox.midY)
            )
            let gather = SpatialGatherParameters(
                disperse: Float(disperse),
                parentHeroRect: dst,
                childContentRect: src,
                heroBoxRect: heroBox,
                neighborGap: neighborGap,
                neighborSpreadScale: neighborSpreadScale,
                neighborBlurRadius: neighborBlurRadius,
                neighborOpacity: neighborOpacity,
                heroChildMix: heroChildMix,
                cardShadowOpacity: cardShadowOpacity,
                cardCornerRadius: cardCornerRadius
            )
            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: s,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: heroChildMix,
                outgoingDim: 0.0,
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: neighborOpacity,
                focusRingRect: heroBox,
                focusRingOpacity: ringOpacity,
                focusRingCornerRadius: cardCornerRadius,
                focusRingStrokeWidth: 2.2,
                spatialGather: gather
            )

        case .lateral:
            return TransitionMath.evaluateCenteredLateralCrossfade(
                progress: t,
                targetRect: dst,
                viewportSize: viewportSize
            )
        }
    }

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize,
        lateralDirection: SIMD2<Float>
    ) -> HierarchyTransitionFrame {
        if direction == .lateral && simd_length(lateralDirection) > 0.01 {
            return TransitionMath.evaluateDirectionalLateral(
                progress: progress,
                targetRect: rawTarget,
                viewportSize: viewportSize,
                lateralDirection: lateralDirection
            )
        }
        return evaluate(
            progress: progress,
            direction: direction,
            sourceRect: rawSource,
            targetRect: rawTarget,
            viewportSize: viewportSize
        )
    }
}

/// 1. Spatially-anchored Hero Zoom Morph (Keynote Magic Move / macOS App Open feel).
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
            return TransitionMath.evaluateCenteredLateralCrossfade(
                progress: t,
                targetRect: dst,
                viewportSize: viewportSize
            )
        }
    }

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize,
        lateralDirection: SIMD2<Float>
    ) -> HierarchyTransitionFrame {
        if direction == .lateral && simd_length(lateralDirection) > 0.01 {
            return TransitionMath.evaluateDirectionalLateral(
                progress: progress,
                targetRect: rawTarget,
                viewportSize: viewportSize,
                lateralDirection: lateralDirection
            )
        }
        return evaluate(
            progress: progress,
            direction: direction,
            sourceRect: rawSource,
            targetRect: rawTarget,
            viewportSize: viewportSize
        )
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
            return TransitionMath.evaluateCenteredLateralCrossfade(
                progress: t,
                targetRect: dst,
                viewportSize: viewportSize
            )
        }
    }

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize,
        lateralDirection: SIMD2<Float>
    ) -> HierarchyTransitionFrame {
        if direction == .lateral && simd_length(lateralDirection) > 0.01 {
            return TransitionMath.evaluateDirectionalLateral(
                progress: progress,
                targetRect: rawTarget,
                viewportSize: viewportSize,
                lateralDirection: lateralDirection
            )
        }
        return evaluate(
            progress: progress,
            direction: direction,
            sourceRect: rawSource,
            targetRect: rawTarget,
            viewportSize: viewportSize
        )
    }
}

/// 3. Built-in showcase runtime-compiled `.metal` shader plugin:
/// Circular aperture / iris spotlight centered on the hero cell's `focusRingRect` at 120Hz.
public struct RadialIrisTransitionPlugin: HierarchyTransitionPlugin {
    public static let pluginID = "radialIris"
    public let id = RadialIrisTransitionPlugin.pluginID
    public let displayName = "Radial Spotlight Iris"
    public let descriptionText = "Silky circular aperture spotlight expanding from or closing onto the hero cell at 120Hz."
    public let defaultDuration: TimeInterval = 0.34
    public let customFragmentFunctionName: String = "ts_radial_iris_transition_fragment"
    public var customFragmentShaderSource: String? { Self.fragmentShaderMSL }

    public init() {}

    public static let fragmentShaderMSL: String = #"""
    fragment float4 ts_radial_iris_transition_fragment(
        TransitionVaryings in [[stage_in]],
        constant TransitionCompositeUniforms &u [[buffer(0)]],
        texture2d<float> outgoingTex [[texture(0)]],
        texture2d<float> incomingTex [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
        float4 backdrop = float4(u.backdropColor.rgb, 1.0);

        float t = clamp(u.timing.x, 0.0, 1.0);
        float e = clamp(u.timing.y, 0.0, 1.0);
        bool isZoomIn = (u.viewportAndFlags.w > 0.5);

        float2 irisCenter = u.focusRingRect.xy + 0.5 * u.focusRingRect.zw;
        float dist = length(in.viewPos - irisCenter);
        float maxR = max(
            max(length(irisCenter - float2(0.0, 0.0)), length(irisCenter - float2(vp.x, 0.0))),
            max(length(irisCenter - float2(0.0, vp.y)), length(irisCenter - vp))
        );
        float minR = max(8.0, 0.32 * min(u.focusRingRect.z, u.focusRingRect.w));
        float feather = max(14.0, 0.045 * maxR);

        float4 outLayer = sampleTransformedLayer(outgoingTex, s, in.viewPos, vp, u.outgoingTransform, 0.0);
        float4 inLayer = sampleTransformedLayer(incomingTex, s, in.viewPos, vp, u.incomingTransform, 0.0);
        float3 outRGB = outLayer.rgb + backdrop.rgb * (1.0 - outLayer.a);
        float3 inRGB = inLayer.rgb + backdrop.rgb * (1.0 - inLayer.a);

        float radius;
        float3 composited;
        if (isZoomIn) {
            radius = mix(minR, maxR * 1.14, e);
            float insideIris = 1.0 - smoothstep(radius - feather, radius + feather, dist);
            float revealFade = smoothstep(0.0, 0.12, t);
            float mask = clamp(insideIris * revealFade, 0.0, 1.0);
            float dimOutside = clamp(u.viewportAndFlags.z, 0.0, 0.65) * (1.0 - mask);
            float3 dimmedOut = outRGB * (1.0 - dimOutside);
            composited = mix(dimmedOut, inRGB, mask);
        } else {
            radius = mix(maxR * 1.14, minR, e);
            float insideIris = 1.0 - smoothstep(radius - feather, radius + feather, dist);
            float closeFade = 1.0 - smoothstep(0.84, 1.0, t);
            float mask = clamp(insideIris * closeFade, 0.0, 1.0);
            float outsideVignette = 0.14 * sin(3.14159265 * t) * (1.0 - mask);
            float3 parentBase = inRGB * (1.0 - outsideVignette);
            composited = mix(parentBase, outRGB, mask);
        }

        // Luminous circular aperture rim gliding smoothly around the spotlight frontier
        float rimWidth = max(3.5, 0.012 * maxR);
        float rimGlow = exp(-pow((dist - radius) / rimWidth, 2.0));
        float rimEnvelope = sin(3.14159265 * t);
        float rimAlpha = clamp(rimGlow * rimEnvelope * 0.58 * u.focusRingColor.a, 0.0, 0.85);
        composited = mix(composited, u.focusRingColor.rgb, rimAlpha);

        return float4(clamp(composited, 0.0, 1.0), 1.0);
    }
    """#

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect rawSource: CGRect,
        targetRect rawTarget: CGRect,
        viewportSize: CGSize
    ) -> HierarchyTransitionFrame {
        let t = TransitionMath.clamp01(progress)
        let e = TransitionMath.criticallyDampedSpring(t, omega: 6.0)
        let src = TransitionMath.sanitizedRect(rawSource, viewportSize: viewportSize)
        let dst = TransitionMath.sanitizedRect(rawTarget, viewportSize: viewportSize)
        let focusRect = TransitionMath.lerpRect(src, dst, e)

        switch direction {
        case .zoomIn:
            let outgoing = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(1.0, 1.16, e),
                fromPivot: CGPoint(x: src.midX, y: src.midY),
                toPivot: CGPoint(x: focusRect.midX, y: focusRect.midY)
            )
            let incoming = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(0.88, 1.0, e),
                fromPivot: CGPoint(x: dst.midX, y: dst.midY),
                toPivot: CGPoint(x: focusRect.midX, y: focusRect.midY)
            )
            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: Float(1.0 - TransitionMath.smoothstep(0.88, 1.0, t)),
                outgoingDim: Float(0.24 * sin(Double.pi * t)),
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: 1.0,
                focusRingRect: focusRect,
                focusRingOpacity: Float(sin(Double.pi * t) * 0.85),
                focusRingCornerRadius: Float(TransitionMath.lerp(6.0, 12.0, e)),
                focusRingStrokeWidth: 2.5
            )

        case .zoomOut:
            let outgoing = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(1.0, 0.84, e),
                fromPivot: CGPoint(x: src.midX, y: src.midY),
                toPivot: CGPoint(x: focusRect.midX, y: focusRect.midY)
            )
            let incoming = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(1.12, 1.0, e),
                fromPivot: CGPoint(x: dst.midX, y: dst.midY),
                toPivot: CGPoint(x: focusRect.midX, y: focusRect.midY)
            )
            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: Float(1.0 - TransitionMath.smoothstep(0.84, 1.0, t)),
                outgoingDim: 0.0,
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: 1.0,
                focusRingRect: focusRect,
                focusRingOpacity: Float(sin(Double.pi * t) * 0.85),
                focusRingCornerRadius: Float(TransitionMath.lerp(12.0, 6.0, e)),
                focusRingStrokeWidth: 2.5
            )

        case .lateral:
            let center = CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)
            let outgoing = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(1.0, 0.96, e),
                fromPivot: center,
                toPivot: center
            )
            let incoming = TransitionMath.pivotScaleTransform(
                scale: TransitionMath.lerp(1.04, 1.0, e),
                fromPivot: center,
                toPivot: center
            )
            return HierarchyTransitionFrame(
                progress: t,
                easedProgress: e,
                outgoingScale: outgoing.scale,
                outgoingOffset: outgoing.offset,
                outgoingOpacity: Float(1.0 - e),
                outgoingDim: Float(0.12 * sin(Double.pi * t)),
                incomingScale: incoming.scale,
                incomingOffset: incoming.offset,
                incomingOpacity: 1.0,
                focusRingRect: dst,
                focusRingOpacity: Float(sin(Double.pi * t) * 0.65),
                focusRingCornerRadius: 8.0,
                focusRingStrokeWidth: 2.0
            )
        }
    }
}

/// 4. Minimal-motion Gentle Crossfade plugin (also used automatically when macOS Reduce Motion is active).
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

/// 6. Ready-to-use runtime-compiled custom `.metal` fragment shader plugin for third-party / user transitions.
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
        fragmentShaderSource: String?,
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

    public func evaluate(
        progress: Double,
        direction: HierarchyTransitionDirection,
        sourceRect: CGRect,
        targetRect: CGRect,
        viewportSize: CGSize,
        lateralDirection: SIMD2<Float>
    ) -> HierarchyTransitionFrame {
        basePlugin.evaluate(
            progress: progress,
            direction: direction,
            sourceRect: sourceRect,
            targetRect: targetRect,
            viewportSize: viewportSize,
            lateralDirection: lateralDirection
        )
    }
}

// MARK: - Extensible Plugin Registry

/// Thread-safe plugin registry for hierarchy transition animations.
public final class HierarchyTransitionRegistry: @unchecked Sendable {
    public static let shared = HierarchyTransitionRegistry()

    /// Protected built-in transition plugin IDs that user manifests can never overwrite.
    public static let builtInPluginIDs: Set<String> = [
        SmoothCameraZoomTransitionPlugin.pluginID,
        SpatialGatherTransitionPlugin.pluginID,
        HeroZoomMorphTransitionPlugin.pluginID,
        SpatialDepthTransitionPlugin.pluginID,
        RadialIrisTransitionPlugin.pluginID,
        CrossfadeTransitionPlugin.pluginID,
        InstantTransitionPlugin.pluginID
    ]

    /// Default #1 hierarchy transition plugin ID (`"smoothCameraZoom"` — 方案 A 镜头丝滑推拉).
    public static let defaultPluginID: String = SmoothCameraZoomTransitionPlugin.pluginID

    /// Convenience alias for `builtInPluginIDs`.
    public static var builtInIDs: Set<String> {
        builtInPluginIDs
    }

    private let lock = NSLock()
    private var orderedIDs: [String] = []
    private var pluginsByID: [String: any HierarchyTransitionPlugin] = [:]
    private var userPluginIDs: Set<String> = []
    private var userPluginManifestURLs: [String: URL] = [:]

    public init() {
        register(SmoothCameraZoomTransitionPlugin())
        register(SpatialGatherTransitionPlugin())
        register(HeroZoomMorphTransitionPlugin())
        register(SpatialDepthTransitionPlugin())
        register(RadialIrisTransitionPlugin())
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

    /// Registers a drop-in user plugin while strictly refusing to clobber built-in plugin IDs.
    @discardableResult
    public func registerUserPlugin(
        _ plugin: any HierarchyTransitionPlugin,
        manifestURL: URL? = nil
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !Self.builtInPluginIDs.contains(plugin.id) else {
            return false
        }
        if pluginsByID[plugin.id] == nil {
            orderedIDs.append(plugin.id)
        }
        pluginsByID[plugin.id] = plugin
        userPluginIDs.insert(plugin.id)
        if let manifestURL {
            userPluginManifestURLs[plugin.id] = manifestURL.standardizedFileURL
        } else {
            userPluginManifestURLs.removeValue(forKey: plugin.id)
        }
        return true
    }

    /// Returns the source manifest URL for a user-loaded transition plugin, or `nil` for built-ins / unknown IDs.
    public func userPluginManifestURL(for id: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard userPluginIDs.contains(id) else { return nil }
        return userPluginManifestURLs[id]
    }

    public func unregister(id: String) {
        lock.lock()
        defer { lock.unlock() }
        pluginsByID.removeValue(forKey: id)
        orderedIDs.removeAll { $0 == id }
        userPluginIDs.remove(id)
        userPluginManifestURLs.removeValue(forKey: id)
    }

    /// Removes every user-loaded plugin previously registered via `registerUserPlugin(_:)`
    /// while leaving all built-in plugins untouched.
    public func unregisterUserPlugins() {
        lock.lock()
        defer { lock.unlock() }
        guard !userPluginIDs.isEmpty else { return }
        let toRemove = userPluginIDs
        for id in toRemove {
            pluginsByID.removeValue(forKey: id)
        }
        orderedIDs.removeAll { toRemove.contains($0) }
        userPluginIDs.removeAll()
        userPluginManifestURLs.removeAll()
    }

    public var loadedUserPluginIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return orderedIDs.filter { userPluginIDs.contains($0) }
    }

    public func contains(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pluginsByID[id] != nil
    }

    public var allPlugins: [any HierarchyTransitionPlugin] {
        lock.lock()
        defer { lock.unlock() }
        return orderedIDs.compactMap { pluginsByID[$0] }
    }

    public func plugin(for id: String) -> any HierarchyTransitionPlugin {
        lock.lock()
        defer { lock.unlock() }
        return pluginsByID[id] ?? SmoothCameraZoomTransitionPlugin()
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

// MARK: - TreeSheetsPluginKit: Drop-In User Plugins Directory Loader

/// Structured result of scanning and loading user transition plugins from disk.
public struct PluginLoadReport: Sendable, Equatable {
    public let loadedIDs: [String]
    public let errors: [String]
    public let shaderErrorsByPluginID: [String: String]

    public init(
        loadedIDs: [String] = [],
        errors: [String] = [],
        shaderErrorsByPluginID: [String: String] = [:]
    ) {
        self.loadedIDs = loadedIDs
        self.errors = errors
        self.shaderErrorsByPluginID = shaderErrorsByPluginID
    }
}

/// JSON manifest schema for drop-in `*.tsplugin.json` / `plugin.json` hierarchy transition plugins.
public struct TransitionPluginManifest: Codable, Sendable, Equatable {
    public let kind: String?
    public let id: String
    public let displayName: String
    public let description: String?
    public let duration: Double?
    public let basePreset: String?
    public let shaderFile: String?
    public let fragmentFunction: String?
    public let respectsReduceMotion: Bool?

    public init(
        kind: String? = nil,
        id: String,
        displayName: String,
        description: String? = nil,
        duration: Double? = nil,
        basePreset: String? = nil,
        shaderFile: String? = nil,
        fragmentFunction: String? = nil,
        respectsReduceMotion: Bool? = nil
    ) {
        self.kind = kind
        self.id = id
        self.displayName = displayName
        self.description = description
        self.duration = duration
        self.basePreset = basePreset
        self.shaderFile = shaderFile
        self.fragmentFunction = fragmentFunction
        self.respectsReduceMotion = respectsReduceMotion
    }
}

/// Scans a user `plugins/` directory for drop-in `*.tsplugin.json` (and `<subfolder>/manifest.tsplugin.json`
/// or `<subfolder>/plugin.json`) transition plugin manifests and loads them safely into `HierarchyTransitionRegistry`.
public enum HierarchyTransitionPluginLoader {
    /// Fragment function entry point for the starter custom Metal ripple shader sample.
    public static let starterRippleFragmentFunctionName: String = "ts_starter_ripple_fragment"

    /// Default fragment function entry point for 1-click scaffolded custom Metal transitions (`PluginScaffolder`).
    public static let scaffoldTransitionFragmentFunctionName: String = "ts_custom_transition_fragment"

    /// Clean, smooth, aspect-correct custom Metal fragment shader generated by `PluginScaffolder`
    /// (Radial Halo Pulse transition built atop `spatialGather`).
    public static let scaffoldTransitionShaderMSL: String = #"""
    // TreeSheetsPluginKit Custom Transition Shader — Radial Halo Pulse
    // Edit this file and click "Reload Plugins" inside TreeSheets (or save with live watcher active)
    // to iterate immediately with live GPU compile diagnostics.
    fragment float4 ts_custom_transition_fragment(
        TransitionVaryings in [[stage_in]],
        constant TransitionCompositeUniforms &u [[buffer(0)]],
        texture2d<float> outgoingTex [[texture(0)]],
        texture2d<float> incomingTex [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
        float4 backdrop = float4(u.backdropColor.rgb, 1.0);

        float t = clamp(u.timing.x, 0.0, 1.0);
        float e = clamp(u.timing.y, 0.0, 1.0);
        float2 focusCenter = u.focusRingRect.xy + 0.5 * u.focusRingRect.zw;
        float2 delta = in.viewPos - focusCenter;
        float dist = length(delta);
        float maxRadius = max(length(vp), 1.0);
        float2 dir = (dist > 0.001) ? (delta / dist) : float2(0.0, 0.0);

        // Subtle radial breathing pull during mid-transition, aspect-correct in pixel coordinates.
        float pulse = sin(3.14159265 * t);
        float pull = pulse * smoothstep(0.0, maxRadius * 0.65, dist) * 6.0;
        float2 outPos = in.viewPos + dir * pull * (1.0 - e);
        float2 inPos = in.viewPos - dir * pull * e;

        float4 outLayer = sampleTransformedLayer(outgoingTex, s, outPos, vp, u.outgoingTransform, 0.0);
        float4 inLayer = sampleTransformedLayer(incomingTex, s, inPos, vp, u.incomingTransform, 0.0);
        float3 outRGB = outLayer.rgb + backdrop.rgb * (1.0 - outLayer.a);
        float3 inRGB = inLayer.rgb + backdrop.rgb * (1.0 - inLayer.a);

        // Soft expanding halo reveal from the focused cell outward.
        float haloRadius = mix(0.0, maxRadius * 1.05, e);
        float feather = max(32.0, 0.12 * maxRadius);
        float reveal = 1.0 - smoothstep(haloRadius - feather, haloRadius + feather, dist);
        float mixFactor = clamp(mix(reveal, e, 0.45), 0.0, 1.0);
        float3 composited = mix(outRGB, inRGB, mixFactor);

        // Subtle accent halo ring along the expanding frontier.
        float haloBand = exp(-pow((dist - haloRadius) / max(22.0, 0.06 * maxRadius), 2.0));
        float glow = haloBand * pulse * 0.24;
        composited = mix(composited, u.focusRingColor.rgb, clamp(glow, 0.0, 0.35));

        return float4(clamp(composited, 0.0, 1.0), 1.0);
    }
    """#

    /// Working custom Metal fragment shader bundled by `Install Starter Samples` (`starter-ripple-transition/ripple.metal`).
    public static let starterRippleShaderMSL: String = #"""
    // TreeSheetsPluginKit Starter Shader — Concentric Water Ripple Transition
    // Edit this file and click "Reload Plugins" inside TreeSheets to see changes live!
    fragment float4 ts_starter_ripple_fragment(
        TransitionVaryings in [[stage_in]],
        constant TransitionCompositeUniforms &u [[buffer(0)]],
        texture2d<float> outgoingTex [[texture(0)]],
        texture2d<float> incomingTex [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
        float4 backdrop = float4(u.backdropColor.rgb, 1.0);

        float t = clamp(u.timing.x, 0.0, 1.0);
        float e = clamp(u.timing.y, 0.0, 1.0);
        float2 center = u.focusRingRect.xy + 0.5 * u.focusRingRect.zw;
        float2 delta = in.viewPos - center;
        float dist = length(delta);
        float maxR = max(length(vp), 1.0);
        float2 dir = (dist > 0.001) ? (delta / dist) : float2(0.0, 0.0);

        float waveEnvelope = sin(3.14159265 * t);
        float waveFront = mix(0.0, maxR * 0.95, e);
        float band = exp(-pow((dist - waveFront) / max(28.0, 0.09 * maxR), 2.0));
        float ripplePhase = sin((dist - waveFront) * 0.085);
        float displacement = ripplePhase * band * waveEnvelope * 18.0;
        float2 displacedPos = in.viewPos + dir * displacement;

        float4 outLayer = sampleTransformedLayer(outgoingTex, s, displacedPos, vp, u.outgoingTransform, 0.0);
        float4 inLayer = sampleTransformedLayer(incomingTex, s, displacedPos, vp, u.incomingTransform, 0.0);
        float3 outRGB = outLayer.rgb + backdrop.rgb * (1.0 - outLayer.a);
        float3 inRGB = inLayer.rgb + backdrop.rgb * (1.0 - inLayer.a);

        float feather = max(24.0, 0.07 * maxR);
        float revealMask = 1.0 - smoothstep(waveFront - feather, waveFront + feather, dist);
        float blend = clamp(mix(revealMask, e, 0.35), 0.0, 1.0);
        float3 composited = mix(outRGB, inRGB, blend);

        float crest = max(0.0, ripplePhase) * band * waveEnvelope * 0.28;
        composited = mix(composited, u.focusRingColor.rgb, clamp(crest, 0.0, 0.45));

        return float4(clamp(composited, 0.0, 1.0), 1.0);
    }
    """#

    /// Concise template written to `<userDataDirectory>/plugins/README.txt` when opened by the user.
    public static let readmeTemplate: String = """
    TreeSheetsPluginKit — Drop-In Plugins (Transitions, Lobster Scripts & Themes)
    =============================================================================

    Place plugin manifests directly in this folder (`*.tsplugin.json`)
    or inside a subfolder (`<plugin-folder>/manifest.tsplugin.json` or `plugin.json`).
    Then choose `View > Hierarchy Transition > Manage Plugins…` (or `Script > Manage Plugins…`)
    and click `Reload Plugins` (or `Install Starter Samples`) inside TreeSheets.

    1) Hierarchy Transition Plugin (`"kind": "transition"`, default when omitted)
    -----------------------------------------------------------------------------
    Example manifest (`my_radial_zoom.tsplugin.json`):
    ```json
    {
      "kind": "transition",
      "id": "myRadialZoom",
      "displayName": "My Radial Zoom",
      "description": "Custom radial spotlight transition",
      "duration": 0.34,
      "basePreset": "spatialGather",
      "shaderFile": "my_shader.metal",
      "fragmentFunction": "ts_custom_transition_fragment"
    }
    ```

    Available `basePreset` values:
      - "spatialGather" (default)
      - "heroZoom"
      - "spatialDepth"
      - "radialIris"
      - "crossfade"
      - "none"

    2) Lobster Command / Script Plugin (`"kind": "script"`)
    -------------------------------------------------------
    Example manifest (`quick_stats.tsplugin.json`):
    ```json
    {
      "kind": "script",
      "id": "quickStats",
      "displayName": "Quick Sheet Summary",
      "description": "Inserts summary counts into the status bar",
      "scriptFile": "summary.lobster",
      "version": "1.0.0",
      "author": "Community"
    }
    ```

    3) Color Palette Theme Plugin (`"kind": "theme"`)
    -------------------------------------------------
    Example manifest (`solarized_paper.tsplugin.json`):
    ```json
    {
      "kind": "theme",
      "id": "solarizedPaper",
      "displayName": "Solarized Paper",
      "description": "Warm eye-friendly palette for long writing sessions",
      "version": "1.0.0",
      "author": "Community",
      "colors": {
        "cursorColor": "#1d4ed8",
        "hoverShadowColor": "#93a1a1",
        "searchColor": "#dc322f",
        "linkColor": "#268bd2",
        "operationColor": "#eee8d5",
        "varAssignColor": "#f4ecd8",
        "varReadColor": "#e3f2fd",
        "viewColor": "#e8f5e9",
        "customColor": "#b58900"
      }
    }
    ```
    Any omitted color key inside `"colors"` preserves the Classic TreeSheets default.

    Notes:
      - Built-in transition and theme plugin IDs cannot be overwritten by user plugins.
      - `shaderFile` and `scriptFile` must reside strictly inside the same plugin directory
        (lexical and symlink path traversal are rejected).
      - Custom `.metal` files receive `TransitionVaryings`, `TransitionCompositeUniforms`,
        `sdRoundedBox`, and `sampleTransformedLayer` automatically if `#include <metal_stdlib>`
        is omitted.
      - Enabled `"kind": "script"` plugins appear automatically in the `Script` menu and can
        be toggled on/off or executed from `Manage Plugins…`.
      - `"kind": "theme"` plugins use standard `#RRGGBB` CSS hex colors and can be applied
        in one click from `Manage Plugins…` without altering saved defaults until clicked.
    """

    /// Discovers manifest URLs deterministically inside `directory` up to 3 subfolder levels deep:
    /// - Top-level `*.tsplugin.json`
    /// - Nested subfolders (e.g. `<plugin>/manifest.tsplugin.json`, `<group>/<plugin>/manifest.tsplugin.json`,
    ///   `plugin.json`, or `*.tsplugin.json`), rejecting symlinked directories escaping `directory`.
    public static func discoverManifestURLs(in directory: URL) -> [URL] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let rootReal = directory.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        var manifests: [URL] = []
        var visitedDirs = Set<String>([rootReal.path])

        func scan(_ currentDir: URL, depth: Int) {
            guard let entries = try? fm.contentsOfDirectory(
                at: currentDir,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            let sortedEntries = entries.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }

            for entry in sortedEntries {
                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &childIsDir) else { continue }
                if childIsDir.boolValue {
                    guard depth < 3 else { continue }
                    let childReal = entry.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
                    guard isStrictlyInside(candidate: childReal, directory: rootReal),
                          visitedDirs.insert(childReal.path).inserted else {
                        continue
                    }
                    scan(entry, depth: depth + 1)
                } else {
                    let lower = entry.lastPathComponent.lowercased()
                    if depth == 0 {
                        if lower.hasSuffix(".tsplugin.json") {
                            manifests.append(entry.standardizedFileURL)
                        }
                    } else if lower == "manifest.tsplugin.json" || lower == "plugin.json" || lower.hasSuffix(".tsplugin.json") {
                        manifests.append(entry.standardizedFileURL)
                    }
                }
            }
        }

        scan(directory, depth: 0)
        return manifests
    }

    /// Cleanly unloads previously loaded user plugins from `registry`, scans `directory`,
    /// validates & registers all valid manifests, and returns a `PluginLoadReport`.
    @discardableResult
    public static func reload(
        from directory: URL,
        into registry: HierarchyTransitionRegistry = .shared
    ) -> PluginLoadReport {
        registry.unregisterUserPlugins()

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return PluginLoadReport(loadedIDs: [], errors: [])
        }

        let manifestURLs = discoverManifestURLs(in: directory)
        var loadedIDs: [String] = []
        var seenUserIDs = Set<String>()
        var errors: [String] = []
        var shaderErrorsByPluginID: [String: String] = [:]

        for manifestURL in manifestURLs {
            let label = relativeLabel(for: manifestURL, under: directory)
            let data: Data
            do {
                data = try Data(contentsOf: manifestURL)
            } catch {
                errors.append("\(label): unreadable manifest (\(error.localizedDescription))")
                continue
            }

            let rawJSONObject: Any
            do {
                rawJSONObject = try JSONSerialization.jsonObject(with: data, options: [])
            } catch {
                errors.append("\(label): malformed JSON manifest (\(error.localizedDescription))")
                continue
            }
            guard let rawDict = rawJSONObject as? [String: Any] else {
                errors.append("\(label): malformed JSON manifest (expected JSON object).")
                continue
            }
            if let rawKind = rawDict["kind"] as? String {
                let normalizedKind = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if normalizedKind == "script" || normalizedKind == "theme" {
                    // Cleanly ignore drop-in Lobster script & color-palette theme plugins; handled by their dedicated loaders.
                    continue
                }
                if !normalizedKind.isEmpty && normalizedKind != "transition" {
                    errors.append("\(label): unsupported plugin kind '\(rawKind)' (expected 'transition', 'script', or 'theme').")
                    continue
                }
            } else if rawDict["kind"] != nil && !(rawDict["kind"] is NSNull) {
                errors.append("\(label): plugin 'kind' must be a string ('transition', 'script', or 'theme').")
                continue
            }

            let manifest: TransitionPluginManifest
            do {
                manifest = try JSONDecoder().decode(TransitionPluginManifest.self, from: data)
            } catch {
                errors.append("\(label): malformed JSON manifest (\(error.localizedDescription))")
                continue
            }

            let pluginID = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pluginID.isEmpty else {
                errors.append("\(label): plugin 'id' must not be empty.")
                continue
            }

            let displayName = manifest.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !displayName.isEmpty else {
                errors.append("\(label): plugin '\(pluginID)' must specify a non-empty 'displayName'.")
                continue
            }

            guard !HierarchyTransitionRegistry.builtInPluginIDs.contains(pluginID) else {
                errors.append("\(label): plugin ID '\(pluginID)' is reserved for a built-in transition plugin.")
                continue
            }

            guard seenUserIDs.insert(pluginID).inserted else {
                errors.append("\(label): duplicate user plugin ID '\(pluginID)'.")
                continue
            }

            let basePlugin = resolveBasePreset(manifest.basePreset)
            let duration: TimeInterval
            if let rawDuration = manifest.duration {
                guard rawDuration.isFinite && rawDuration >= 0.0 else {
                    errors.append("\(label): plugin '\(pluginID)' has invalid duration '\(rawDuration)'.")
                    continue
                }
                duration = min(5.0, rawDuration)
            } else {
                duration = basePlugin.defaultDuration
            }

            let fragmentFnName = (manifest.fragmentFunction?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? "ts_custom_transition_fragment"

            var shaderSource: String? = nil
            var shaderFileLabel: String? = nil
            if let rawShaderFile = manifest.shaderFile {
                let shaderRel = rawShaderFile.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !shaderRel.isEmpty else {
                    errors.append("\(label): plugin '\(pluginID)' has empty 'shaderFile'.")
                    continue
                }
                switch resolveContainedShaderURL(relativeShaderFile: shaderRel, manifestURL: manifestURL) {
                case .failure(let reason):
                    errors.append("\(label): \(reason)")
                    continue
                case .success(let shaderURL):
                    guard fm.isReadableFile(atPath: shaderURL.path) else {
                        errors.append("\(label): shader file '\(shaderRel)' does not exist or is unreadable.")
                        continue
                    }
                    do {
                        let source = try String(contentsOf: shaderURL, encoding: .utf8)
                        if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            errors.append("\(label): shader file '\(shaderRel)' is empty.")
                            continue
                        }
                        shaderSource = source
                        shaderFileLabel = relativeLabel(for: shaderURL, under: directory)
                    } catch {
                        errors.append("\(label): failed reading shader file '\(shaderRel)' (\(error.localizedDescription)).")
                        continue
                    }
                }
            }

            let descriptionText = manifest.description?.trimmingCharacters(in: .whitespacesAndNewlines)
            let plugin = CustomMetalTransitionPlugin(
                id: pluginID,
                displayName: displayName,
                descriptionText: (descriptionText?.isEmpty == false)
                    ? descriptionText!
                    : "User drop-in transition plugin (\(label)).",
                defaultDuration: duration,
                respectsReduceMotionByFallingBackToCrossfade: manifest.respectsReduceMotion ?? true,
                fragmentShaderSource: shaderSource,
                fragmentFunctionName: fragmentFnName,
                basePlugin: basePlugin
            )

            if registry.registerUserPlugin(plugin, manifestURL: manifestURL) {
                loadedIDs.append(pluginID)
                // Validate custom Metal fragment shaders eagerly on reload so plugin authors see live
                // compile diagnostics in the Plugins Manager while preserving zero-crash runtime fallback.
                if let src = shaderSource,
                   let shaderErr = TreeSheetsMetalShaders.validateCustomTransitionShader(
                       source: src,
                       entryPoint: fragmentFnName
                   ) {
                    shaderErrorsByPluginID[pluginID] = shaderErr
                    let diagLabel = shaderFileLabel ?? label
                    errors.append("\(diagLabel): Metal shader compile error — \(shaderErr)")
                }
            } else {
                errors.append("\(label): refused to overwrite built-in plugin '\(pluginID)'.")
            }
        }

        return PluginLoadReport(
            loadedIDs: loadedIDs,
            errors: errors,
            shaderErrorsByPluginID: shaderErrorsByPluginID
        )
    }

    /// Convenience lookup for the manifest URL of a user-loaded transition plugin.
    public static func userPluginManifestURL(
        for id: String,
        in registry: HierarchyTransitionRegistry = .shared
    ) -> URL? {
        registry.userPluginManifestURL(for: id)
    }

    private static func resolveBasePreset(_ presetID: String?) -> any HierarchyTransitionPlugin {
        switch presetID?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case SmoothCameraZoomTransitionPlugin.pluginID:
            return SmoothCameraZoomTransitionPlugin()
        case SpatialGatherTransitionPlugin.pluginID:
            return SpatialGatherTransitionPlugin()
        case HeroZoomMorphTransitionPlugin.pluginID:
            return HeroZoomMorphTransitionPlugin()
        case SpatialDepthTransitionPlugin.pluginID:
            return SpatialDepthTransitionPlugin()
        case RadialIrisTransitionPlugin.pluginID:
            return RadialIrisTransitionPlugin()
        case CrossfadeTransitionPlugin.pluginID, "gentleCrossfade":
            return CrossfadeTransitionPlugin()
        case InstantTransitionPlugin.pluginID:
            return InstantTransitionPlugin()
        default:
            return SmoothCameraZoomTransitionPlugin()
        }
    }

    private static func relativeLabel(for url: URL, under directory: URL) -> String {
        let dirPath = directory.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        if filePath.hasPrefix(prefix) {
            return String(filePath.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }

    private enum ShaderPathError: Error, CustomStringConvertible {
        case invalid(String)

        var description: String {
            switch self {
            case .invalid(let msg): return msg
            }
        }
    }

    /// Verifies that `relativeShaderFile` resolves strictly inside the plugin's directory via
    /// both lexical `.standardizedFileURL` and symlink-resolved `.resolvingSymlinksInPath().standardizedFileURL`.
    private static func resolveContainedShaderURL(
        relativeShaderFile: String,
        manifestURL: URL
    ) -> Result<URL, ShaderPathError> {
        if (relativeShaderFile as NSString).isAbsolutePath || relativeShaderFile.hasPrefix("/") || relativeShaderFile.hasPrefix("~") {
            return .failure(.invalid("path traversal rejected: shaderFile '\(relativeShaderFile)' must be relative to the plugin directory."))
        }

        let pluginDirStd = manifestURL.deletingLastPathComponent().standardizedFileURL
        let candidateStd = pluginDirStd.appendingPathComponent(relativeShaderFile).standardizedFileURL
        guard isStrictlyInside(candidate: candidateStd, directory: pluginDirStd) else {
            return .failure(.invalid("path traversal rejected: shaderFile '\(relativeShaderFile)' escapes plugin directory."))
        }

        let pluginDirReal = pluginDirStd.resolvingSymlinksInPath().standardizedFileURL
        let candidateReal = candidateStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: candidateReal, directory: pluginDirReal) else {
            return .failure(.invalid("path traversal rejected: symlinked shaderFile '\(relativeShaderFile)' escapes plugin directory."))
        }

        return .success(candidateStd)
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }
}

// MARK: - Atomic User Transition Parameter & Metal Shader Editor (`TransitionPluginEditor`)

public enum TransitionPluginEditError: LocalizedError, Equatable {
    case builtInTransitionProtected(String)
    case transitionNotFound(String)
    case shaderFileNotFound(String)
    case invalidSettings(String)
    case invalidSource(String)
    case symlinkOrEscapeRejected(String)
    case invalidManifest(String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .builtInTransitionProtected(let msg),
             .transitionNotFound(let msg),
             .shaderFileNotFound(let msg),
             .invalidSettings(let msg),
             .invalidSource(let msg),
             .symlinkOrEscapeRejected(let msg),
             .invalidManifest(let msg),
             .writeFailed(let msg):
            return msg
        }
    }
}

public struct UpdatedTransitionPluginSummary: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let duration: TimeInterval
    public let basePreset: String
    public let respectsReduceMotion: Bool
    public let manifestURL: URL

    public init(
        id: String,
        displayName: String,
        duration: TimeInterval,
        basePreset: String,
        respectsReduceMotion: Bool,
        manifestURL: URL
    ) {
        self.id = id
        self.displayName = displayName
        self.duration = duration
        self.basePreset = basePreset
        self.respectsReduceMotion = respectsReduceMotion
        self.manifestURL = manifestURL
    }
}

/// Safely and atomically edits user `"kind": "transition"` plugin manifests and custom `.metal` shaders
/// strictly inside `<userDataDirectory>/plugins/`, enforcing built-in protection, lexical + component-walk
/// symlink + real-path containment, and size limits (<= 256 KiB).
public enum TransitionPluginEditor {
    public static let minDuration: TimeInterval = 0.15
    public static let maxDuration: TimeInterval = 1.20
    public static let maxShaderFileBytes: Int = 256 * 1024

    public static let basePresetOptions: [(id: String, titleKey: String)] = [
        (SmoothCameraZoomTransitionPlugin.pluginID, "Smooth Camera Zoom"),
        (SpatialGatherTransitionPlugin.pluginID, "Spatial Gather & Disperse"),
        (HeroZoomMorphTransitionPlugin.pluginID, "Hero Zoom Morph"),
        (SpatialDepthTransitionPlugin.pluginID, "Spatial Depth"),
        (CrossfadeTransitionPlugin.pluginID, "Gentle Crossfade"),
        (RadialIrisTransitionPlugin.pluginID, "Radial Spotlight Iris")
    ]

    public static func normalizeBasePreset(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case SmoothCameraZoomTransitionPlugin.pluginID:
            return SmoothCameraZoomTransitionPlugin.pluginID
        case SpatialGatherTransitionPlugin.pluginID:
            return SpatialGatherTransitionPlugin.pluginID
        case HeroZoomMorphTransitionPlugin.pluginID:
            return HeroZoomMorphTransitionPlugin.pluginID
        case SpatialDepthTransitionPlugin.pluginID:
            return SpatialDepthTransitionPlugin.pluginID
        case CrossfadeTransitionPlugin.pluginID, "gentleCrossfade":
            return CrossfadeTransitionPlugin.pluginID
        case RadialIrisTransitionPlugin.pluginID:
            return RadialIrisTransitionPlugin.pluginID
        default:
            return nil
        }
    }

    @discardableResult
    public static func updateUserTransitionSettings(
        pluginID rawPluginID: String,
        displayName rawDisplayName: String,
        duration rawDuration: TimeInterval,
        basePreset rawBasePreset: String,
        respectsReduceMotion: Bool,
        pluginsDirectory: URL,
        registry: HierarchyTransitionRegistry = .shared
    ) throws -> UpdatedTransitionPluginSummary {
        let trimmedID = rawPluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw TransitionPluginEditError.transitionNotFound("Transition plugin ID must not be empty.")
        }

        if HierarchyTransitionRegistry.builtInIDs.contains(trimmedID) {
            throw TransitionPluginEditError.builtInTransitionProtected(
                "Built-in transition '\(trimmedID)' cannot be modified directly. Duplicate it to customize."
            )
        }

        let trimmedDisplayName = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDisplayName.isEmpty else {
            throw TransitionPluginEditError.invalidSettings("Transition displayName must not be empty.")
        }

        guard rawDuration.isFinite && rawDuration >= minDuration && rawDuration <= maxDuration else {
            throw TransitionPluginEditError.invalidSettings(
                "Transition duration must be between \(minDuration)s and \(maxDuration)s (got \(rawDuration))."
            )
        }
        let roundedDuration = (rawDuration * 100.0).rounded() / 100.0

        guard let canonicalPreset = normalizeBasePreset(rawBasePreset) else {
            throw TransitionPluginEditError.invalidSettings(
                "Invalid basePreset '\(rawBasePreset)'. Expected one of: spatialGather, heroZoom, spatialDepth, crossfade, radialIris."
            )
        }

        let (manifestStd, existingDict) = try resolveAndLoadValidatedManifest(
            pluginID: trimmedID,
            pluginsDirectory: pluginsDirectory,
            registry: registry
        )

        var manifestDict = existingDict
        manifestDict["displayName"] = trimmedDisplayName
        manifestDict["duration"] = roundedDuration
        manifestDict["basePreset"] = canonicalPreset
        manifestDict["respectsReduceMotion"] = respectsReduceMotion

        var encodedData: Data
        do {
            encodedData = try JSONSerialization.data(
                withJSONObject: manifestDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encodedData.append(0x0A)
        } catch {
            throw TransitionPluginEditError.writeFailed(
                "Could not encode updated transition manifest: \(error.localizedDescription)"
            )
        }

        do {
            try encodedData.write(to: manifestStd, options: .atomic)
        } catch {
            throw TransitionPluginEditError.writeFailed(
                "Could not write updated transition manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        return UpdatedTransitionPluginSummary(
            id: trimmedID,
            displayName: trimmedDisplayName,
            duration: roundedDuration,
            basePreset: canonicalPreset,
            respectsReduceMotion: respectsReduceMotion,
            manifestURL: manifestStd
        )
    }

    /// Reads the custom `.metal` fragment shader source of a user transition plugin strictly inside
    /// `<userDataDirectory>/plugins/`, enforcing built-in protection, symlink/containment guards,
    /// and a 256 KiB size cap.
    public static func readUserShaderSource(
        pluginID rawPluginID: String,
        pluginsDirectory: URL,
        registry: HierarchyTransitionRegistry = .shared
    ) throws -> (url: URL, entryPoint: String, source: String) {
        let resolved = try resolveValidatedShaderFile(
            pluginID: rawPluginID,
            pluginsDirectory: pluginsDirectory,
            registry: registry
        )

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.shaderURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw TransitionPluginEditError.shaderFileNotFound(
                "Shader file does not exist: \(resolved.shaderURL.lastPathComponent)"
            )
        }

        if let attrs = try? fm.attributesOfItem(atPath: resolved.shaderURL.path),
           let fileSize = (attrs[.size] as? NSNumber)?.intValue,
           fileSize > maxShaderFileBytes {
            throw TransitionPluginEditError.invalidSource(
                "Shader file '\(resolved.shaderURL.lastPathComponent)' exceeds the 256 KiB limit (\(fileSize) bytes)."
            )
        }

        let data: Data
        do {
            data = try Data(contentsOf: resolved.shaderURL)
        } catch {
            throw TransitionPluginEditError.invalidSource(
                "Could not read shader file '\(resolved.shaderURL.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        guard data.count <= maxShaderFileBytes else {
            throw TransitionPluginEditError.invalidSource(
                "Shader file '\(resolved.shaderURL.lastPathComponent)' exceeds the 256 KiB limit (\(data.count) bytes)."
            )
        }

        guard let source = String(data: data, encoding: .utf8) else {
            throw TransitionPluginEditError.invalidSource(
                "Shader file '\(resolved.shaderURL.lastPathComponent)' is not valid UTF-8 text."
            )
        }

        return (url: resolved.shaderURL, entryPoint: resolved.entryPoint, source: source)
    }

    /// Atomically writes updated `.metal` fragment shader source for a user transition plugin inside
    /// `<userDataDirectory>/plugins/` and immediately validates it on the Metal compiler, returning any
    /// compiler diagnostic (`nil` if valid).
    @discardableResult
    public static func updateUserShaderSource(
        pluginID rawPluginID: String,
        source: String,
        pluginsDirectory: URL,
        registry: HierarchyTransitionRegistry = .shared
    ) throws -> (url: URL, compileError: String?) {
        let resolved = try resolveValidatedShaderFile(
            pluginID: rawPluginID,
            pluginsDirectory: pluginsDirectory,
            registry: registry
        )

        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TransitionPluginEditError.invalidSource("Metal shader source must not be empty.")
        }

        let data = Data(source.utf8)
        guard data.count <= maxShaderFileBytes else {
            throw TransitionPluginEditError.invalidSource(
                "Metal shader source exceeds the 256 KiB limit (\(data.count) bytes)."
            )
        }

        do {
            try data.write(to: resolved.shaderURL, options: .atomic)
        } catch {
            throw TransitionPluginEditError.writeFailed(
                "Could not write shader file '\(resolved.shaderURL.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        let compileError = TreeSheetsMetalShaders.validateCustomTransitionShader(
            source: source,
            entryPoint: resolved.entryPoint
        )
        return (url: resolved.shaderURL, compileError: compileError)
    }

    private static func resolveAndLoadValidatedManifest(
        pluginID trimmedID: String,
        pluginsDirectory: URL,
        registry: HierarchyTransitionRegistry
    ) throws -> (manifestURL: URL, manifestDict: [String: Any]) {
        guard !trimmedID.isEmpty else {
            throw TransitionPluginEditError.transitionNotFound("Transition plugin ID must not be empty.")
        }

        if HierarchyTransitionRegistry.builtInIDs.contains(trimmedID) {
            throw TransitionPluginEditError.builtInTransitionProtected(
                "Built-in transition '\(trimmedID)' cannot be modified directly. Duplicate it to customize."
            )
        }

        guard let rawManifestURL = registry.userPluginManifestURL(for: trimmedID) else {
            throw TransitionPluginEditError.transitionNotFound("Transition plugin '\(trimmedID)' not found.")
        }

        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: pluginsRootStd.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw TransitionPluginEditError.symlinkOrEscapeRejected(
                "Plugins directory does not exist: \(pluginsRootStd.path)"
            )
        }

        let manifestStd = rawManifestURL.standardizedFileURL
        try validatePathContainedWithoutSymlinks(
            candidateStd: manifestStd,
            pluginsRootStd: pluginsRootStd,
            kindLabel: "transition manifest",
            fm: fm
        )

        var manifestIsDir: ObjCBool = false
        guard fm.fileExists(atPath: manifestStd.path, isDirectory: &manifestIsDir), !manifestIsDir.boolValue else {
            throw TransitionPluginEditError.transitionNotFound(
                "Transition manifest file does not exist: \(manifestStd.lastPathComponent)"
            )
        }

        let existingData: Data
        do {
            existingData = try Data(contentsOf: manifestStd)
        } catch {
            throw TransitionPluginEditError.invalidManifest(
                "Could not read transition manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        let parsedObject: Any
        do {
            parsedObject = try JSONSerialization.jsonObject(with: existingData, options: [])
        } catch {
            throw TransitionPluginEditError.invalidManifest(
                "Malformed JSON in transition manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        guard let manifestDict = parsedObject as? [String: Any] else {
            throw TransitionPluginEditError.invalidManifest(
                "Malformed transition manifest '\(manifestStd.lastPathComponent)': expected a JSON object."
            )
        }

        if let rawKind = manifestDict["kind"] as? String {
            let normalizedKind = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalizedKind.isEmpty && normalizedKind != "transition" {
                throw TransitionPluginEditError.invalidManifest(
                    "Manifest '\(manifestStd.lastPathComponent)' is not a transition plugin."
                )
            }
        } else if manifestDict["kind"] != nil && !(manifestDict["kind"] is NSNull) {
            throw TransitionPluginEditError.invalidManifest(
                "Manifest '\(manifestStd.lastPathComponent)' has invalid 'kind'."
            )
        }

        return (manifestURL: manifestStd, manifestDict: manifestDict)
    }

    private static func resolveValidatedShaderFile(
        pluginID rawPluginID: String,
        pluginsDirectory: URL,
        registry: HierarchyTransitionRegistry
    ) throws -> (manifestURL: URL, shaderURL: URL, entryPoint: String) {
        let trimmedID = rawPluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        let (manifestStd, manifestDict) = try resolveAndLoadValidatedManifest(
            pluginID: trimmedID,
            pluginsDirectory: pluginsDirectory,
            registry: registry
        )

        guard let rawShaderFile = manifestDict["shaderFile"] as? String else {
            throw TransitionPluginEditError.shaderFileNotFound(
                "Transition plugin '\(trimmedID)' does not declare a custom .metal shader file."
            )
        }
        let shaderRel = rawShaderFile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !shaderRel.isEmpty else {
            throw TransitionPluginEditError.shaderFileNotFound(
                "Transition plugin '\(trimmedID)' has an empty 'shaderFile'."
            )
        }
        if (shaderRel as NSString).isAbsolutePath || shaderRel.hasPrefix("/") || shaderRel.hasPrefix("~") {
            throw TransitionPluginEditError.symlinkOrEscapeRejected(
                "Refusing shaderFile '\(shaderRel)': path must be relative to the plugin directory."
            )
        }
        guard shaderRel.lowercased().hasSuffix(".metal") else {
            throw TransitionPluginEditError.invalidManifest(
                "Transition plugin '\(trimmedID)' shaderFile '\(shaderRel)' must be a .metal file."
            )
        }

        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        let pluginDirStd = manifestStd.deletingLastPathComponent().standardizedFileURL
        let shaderStd = pluginDirStd.appendingPathComponent(shaderRel).standardizedFileURL

        guard isStrictlyInside(candidate: shaderStd, directory: pluginDirStd) else {
            throw TransitionPluginEditError.symlinkOrEscapeRejected(
                "Refusing shaderFile '\(shaderRel)': path escapes plugin directory."
            )
        }

        try validatePathContainedWithoutSymlinks(
            candidateStd: shaderStd,
            pluginsRootStd: pluginsRootStd,
            kindLabel: "transition shader",
            fm: fm
        )

        let pluginDirReal = pluginDirStd.resolvingSymlinksInPath().standardizedFileURL
        let shaderReal = shaderStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: shaderReal, directory: pluginDirReal) else {
            throw TransitionPluginEditError.symlinkOrEscapeRejected(
                "Refusing shaderFile '\(shaderRel)': resolved path escapes plugin directory."
            )
        }

        let entryPoint = (manifestDict["fragmentFunction"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
            ?? "ts_custom_transition_fragment"

        return (manifestURL: manifestStd, shaderURL: shaderStd, entryPoint: entryPoint)
    }

    private static func validatePathContainedWithoutSymlinks(
        candidateStd: URL,
        pluginsRootStd: URL,
        kindLabel: String,
        fm: FileManager
    ) throws {
        guard isStrictlyInside(candidate: candidateStd, directory: pluginsRootStd) else {
            throw TransitionPluginEditError.symlinkOrEscapeRejected(
                "Refusing to access \(kindLabel) outside plugins directory."
            )
        }

        let rootPrefix = pluginsRootStd.path.hasSuffix("/") ? pluginsRootStd.path : pluginsRootStd.path + "/"
        let relativePath = String(candidateStd.path.dropFirst(rootPrefix.count))
        let relativeComponents = relativePath.split(separator: "/").map(String.init)
        guard !relativeComponents.isEmpty else {
            throw TransitionPluginEditError.symlinkOrEscapeRejected(
                "Refusing to access invalid \(kindLabel) path."
            )
        }

        var walkURL = pluginsRootStd
        for component in relativeComponents {
            walkURL = walkURL.appendingPathComponent(component)
            if isSymbolicLink(atPath: walkURL.path, fm: fm) {
                throw TransitionPluginEditError.symlinkOrEscapeRejected(
                    "Refusing to access symlinked \(kindLabel) or directory '\(component)'."
                )
            }
        }

        let pluginsRootReal = pluginsRootStd.resolvingSymlinksInPath().standardizedFileURL
        let candidateReal = candidateStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: candidateReal, directory: pluginsRootReal) else {
            throw TransitionPluginEditError.symlinkOrEscapeRejected(
                "Refusing to access \(kindLabel) whose resolved path escapes plugins directory."
            )
        }
    }

    private static func isSymbolicLink(atPath path: String, fm: FileManager) -> Bool {
        if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            return true
        }
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let type = attrs[.type] as? FileAttributeType,
           type == .typeSymbolicLink {
            return true
        }
        return false
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
