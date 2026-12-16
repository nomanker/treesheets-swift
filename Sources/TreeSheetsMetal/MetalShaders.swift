import Foundation
import Metal
import simd

// MARK: - GPU Buffer Structs (16-Byte SIMD4 Aligned for Exact Swift <-> Metal Parity)

public struct MetalUniforms: Sendable {
    /// `(viewportWidthPoints, viewportHeightPoints, cameraPanXPoints, cameraPanYPoints)`
    public var viewportAndPan: SIMD4<Float>
    /// `(cameraZoom, contentsScale, invertCanvasFlag, 0)`
    public var zoomAndScale: SIMD4<Float>

    public init(
        viewportWidth: Float,
        viewportHeight: Float,
        panX: Float,
        panY: Float,
        zoom: Float,
        contentsScale: Float,
        inverted: Bool = false
    ) {
        self.viewportAndPan = SIMD4<Float>(viewportWidth, viewportHeight, panX, panY)
        self.zoomAndScale = SIMD4<Float>(zoom, contentsScale, inverted ? 1.0 : 0.0, 0.0)
    }
}

public enum SDFShapeKind: Float, Sendable {
    case roundedRect = 0.0
    case noteTriangle = 1.0
    case lineSegment = 2.0
}

public struct SDFRectInstance: Sendable {
    /// `(x, y, w, h)` in document space (or `(x1, y1, x2, y2)` when `shapeKind == .lineSegment`).
    public var rect: SIMD4<Float>
    /// Straight RGBA fill color `(0...1)`.
    public var fillColor: SIMD4<Float>
    /// Straight RGBA stroke color `(0...1)`.
    public var strokeColor: SIMD4<Float>
    /// Straight RGBA drop-shadow / hover-glow color `(0...1)`.
    public var shadowColor: SIMD4<Float>
    /// `(cornerRadius, strokeWidth, shadowBlur, shadowOffsetY)` in document units.
    public var radii: SIMD4<Float>
    /// `(dashOn, dashOff, shapeKind, capStyle)` (`capStyle > 0.5` = round cap for line segments).
    public var dashAndShape: SIMD4<Float>

    public init(
        rect: SIMD4<Float>,
        fillColor: SIMD4<Float> = .zero,
        strokeColor: SIMD4<Float> = .zero,
        shadowColor: SIMD4<Float> = .zero,
        cornerRadius: Float = 0.0,
        strokeWidth: Float = 0.0,
        shadowBlur: Float = 0.0,
        shadowOffsetY: Float = 0.0,
        dashOn: Float = 0.0,
        dashOff: Float = 0.0,
        shapeKind: SDFShapeKind = .roundedRect,
        roundCap: Bool = false
    ) {
        self.rect = rect
        self.fillColor = fillColor
        self.strokeColor = strokeColor
        self.shadowColor = shadowColor
        self.radii = SIMD4<Float>(cornerRadius, strokeWidth, shadowBlur, shadowOffsetY)
        self.dashAndShape = SIMD4<Float>(dashOn, dashOff, shapeKind.rawValue, roundCap ? 1.0 : 0.0)
    }
}

public struct GlyphInstance: Sendable {
    /// `(x, y, w, h)` in document space.
    public var rect: SIMD4<Float>
    /// `(u0, v0, u1, v1)` normalized coordinates in the glyph atlas page.
    public var uvRect: SIMD4<Float>
    /// Straight RGBA tint color for monochrome glyphs; `(1, 1, 1, opacity)` for color emoji glyphs.
    public var color: SIMD4<Float>

    public init(rect: SIMD4<Float>, uvRect: SIMD4<Float>, color: SIMD4<Float>) {
        self.rect = rect
        self.uvRect = uvRect
        self.color = color
    }
}

public struct ImageQuadInstance: Sendable {
    /// `(x, y, w, h)` in document space.
    public var rect: SIMD4<Float>
    /// `(u0, v0, u1, v1)` normalized texture coordinates.
    public var uvRect: SIMD4<Float>
    /// `(cornerRadius, opacity, 0, 0)`.
    public var params: SIMD4<Float>

    public init(
        rect: SIMD4<Float>,
        uvRect: SIMD4<Float> = SIMD4<Float>(0.0, 0.0, 1.0, 1.0),
        cornerRadius: Float = 0.0,
        opacity: Float = 1.0
    ) {
        self.rect = rect
        self.uvRect = uvRect
        self.params = SIMD4<Float>(cornerRadius, opacity, 0.0, 0.0)
    }
}

/// 16-byte SIMD4-aligned uniforms for the 120Hz Metal hierarchy transition compositor pass.
public struct TransitionCompositeUniforms: Sendable {
    /// `(viewportWidthPoints, viewportHeightPoints, outgoingDim, incomingOnTopFlag)`
    public var viewportAndFlags: SIMD4<Float>
    /// `(scale, offsetXPoints, offsetYPoints, opacity)`
    public var outgoingTransform: SIMD4<Float>
    /// `(scale, offsetXPoints, offsetYPoints, opacity)`
    public var incomingTransform: SIMD4<Float>
    /// `(x, y, w, h)` in viewport points.
    public var focusRingRect: SIMD4<Float>
    /// `(cornerRadius, strokeWidth, opacity, contentsScale)`
    public var focusRingStyle: SIMD4<Float>
    /// Straight RGBA color for the animated hero focus ring.
    public var focusRingColor: SIMD4<Float>
    /// Straight RGBA backdrop color behind transformed layers.
    public var backdropColor: SIMD4<Float>
    /// `(linearProgress, easedProgress, 0, 0)` available to built-in and custom `.metal` transition plugins.
    public var timing: SIMD4<Float>
    /// `(hx, hy, hw, hh)` hero cell rectangle inside the parent viewport (viewport points).
    public var parentHeroRect: SIMD4<Float>
    /// `(cx, cy, cw, ch)` expanded sub-level content rectangle inside the child viewport (viewport points).
    public var childContentRect: SIMD4<Float>
    /// `(bx, by, bw, bh)` current animated hero card rectangle (viewport points).
    public var heroBoxRect: SIMD4<Float>
    /// `(spatialGatherEnabledFlag, neighborGap, neighborSpreadScale, neighborBlurRadius)`
    public var gatherMotion: SIMD4<Float>
    /// `(neighborOpacity, heroChildMix, cardShadowOpacity, cardCornerRadius)`
    public var gatherVisual: SIMD4<Float>

    public init(
        viewportSize: CGSize,
        contentsScale: CGFloat,
        frame: HierarchyTransitionFrame,
        incomingOnTop: Bool,
        focusRingColor: SIMD4<Float>,
        backdropColor: SIMD4<Float>
    ) {
        self.viewportAndFlags = SIMD4<Float>(
            Float(max(1.0, viewportSize.width)),
            Float(max(1.0, viewportSize.height)),
            frame.outgoingDim,
            incomingOnTop ? 1.0 : 0.0
        )
        self.outgoingTransform = SIMD4<Float>(
            frame.outgoingScale,
            frame.outgoingOffset.x,
            frame.outgoingOffset.y,
            frame.outgoingOpacity
        )
        self.incomingTransform = SIMD4<Float>(
            frame.incomingScale,
            frame.incomingOffset.x,
            frame.incomingOffset.y,
            frame.incomingOpacity
        )
        self.focusRingRect = SIMD4<Float>(
            Float(frame.focusRingRect.origin.x),
            Float(frame.focusRingRect.origin.y),
            Float(frame.focusRingRect.width),
            Float(frame.focusRingRect.height)
        )
        self.focusRingStyle = SIMD4<Float>(
            frame.focusRingCornerRadius,
            frame.focusRingStrokeWidth,
            frame.focusRingOpacity,
            Float(max(1.0, contentsScale))
        )
        self.focusRingColor = focusRingColor
        self.backdropColor = backdropColor
        self.timing = SIMD4<Float>(Float(frame.progress), Float(frame.easedProgress), 0.0, 0.0)

        if let g = frame.spatialGather {
            self.parentHeroRect = SIMD4<Float>(
                Float(g.parentHeroRect.origin.x),
                Float(g.parentHeroRect.origin.y),
                Float(max(1.0, g.parentHeroRect.width)),
                Float(max(1.0, g.parentHeroRect.height))
            )
            self.childContentRect = SIMD4<Float>(
                Float(g.childContentRect.origin.x),
                Float(g.childContentRect.origin.y),
                Float(max(1.0, g.childContentRect.width)),
                Float(max(1.0, g.childContentRect.height))
            )
            self.heroBoxRect = SIMD4<Float>(
                Float(g.heroBoxRect.origin.x),
                Float(g.heroBoxRect.origin.y),
                Float(max(1.0, g.heroBoxRect.width)),
                Float(max(1.0, g.heroBoxRect.height))
            )
            self.gatherMotion = SIMD4<Float>(
                1.0,
                g.neighborGap,
                g.neighborSpreadScale,
                g.neighborBlurRadius
            )
            self.gatherVisual = SIMD4<Float>(
                g.neighborOpacity,
                g.heroChildMix,
                g.cardShadowOpacity,
                g.cardCornerRadius
            )
        } else if let z = frame.smoothCameraZoom {
            self.parentHeroRect = .zero
            self.childContentRect = SIMD4<Float>(
                Float(z.childContentRect.origin.x),
                Float(z.childContentRect.origin.y),
                Float(max(1.0, z.childContentRect.width)),
                Float(max(1.0, z.childContentRect.height))
            )
            self.heroBoxRect = .zero
            self.gatherMotion = SIMD4<Float>(2.0, 0.0, 0.0, 0.0)
            self.gatherVisual = SIMD4<Float>(z.unclippedChildMix, 0.0, 0.0, 0.0)
        } else {
            self.parentHeroRect = .zero
            self.childContentRect = .zero
            self.heroBoxRect = .zero
            self.gatherMotion = .zero
            self.gatherVisual = .zero
        }
    }
}

// MARK: - Runtime Metal Pipeline Compilation

public enum TreeSheetsMetalError: LocalizedError {
    case metalDeviceUnavailable
    case commandQueueCreationFailed
    case shaderCompilationFailed(String)
    case textureCreationFailed
    case imageEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .metalDeviceUnavailable:
            return "No Metal GPU device is available."
        case .commandQueueCreationFailed:
            return "Failed to create Metal command queue."
        case .shaderCompilationFailed(let detail):
            return "Metal shader compilation failed: \(detail)"
        case .textureCreationFailed:
            return "Failed to allocate Metal texture."
        case .imageEncodingFailed:
            return "Failed to encode rendered image."
        }
    }
}

public struct TreeSheetsMetalPipelines {
    public let pixelFormat: MTLPixelFormat
    public let transitionVertexFunction: MTLFunction
    public let sdfPipeline: MTLRenderPipelineState
    public let monoGlyphPipeline: MTLRenderPipelineState
    public let colorGlyphPipeline: MTLRenderPipelineState
    public let imagePipeline: MTLRenderPipelineState
    public let transitionPipeline: MTLRenderPipelineState

    public init(device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        self.pixelFormat = pixelFormat
        let options = MTLCompileOptions()
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: TreeSheetsMetalShaders.mslSource, options: options)
        } catch {
            throw TreeSheetsMetalError.shaderCompilationFailed(error.localizedDescription)
        }
        guard let transitionVertexFn = library.makeFunction(name: "ts_transition_vertex") else {
            throw TreeSheetsMetalError.shaderCompilationFailed("Missing shader entry point ts_transition_vertex.")
        }
        self.transitionVertexFunction = transitionVertexFn

        func makePipeline(vertexName: String, fragmentName: String, label: String) throws -> MTLRenderPipelineState {
            guard let vfn = library.makeFunction(name: vertexName),
                  let ffn = library.makeFunction(name: fragmentName) else {
                throw TreeSheetsMetalError.shaderCompilationFailed("Missing shader entry points \(vertexName)/\(fragmentName).")
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.label = label
            desc.vertexFunction = vfn
            desc.fragmentFunction = ffn
            guard let attachment = desc.colorAttachments[0] else {
                throw TreeSheetsMetalError.shaderCompilationFailed("Missing color attachment 0.")
            }
            attachment.pixelFormat = pixelFormat
            attachment.isBlendingEnabled = true
            // Premultiplied alpha Porter-Duff SrcOver
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha

            do {
                return try device.makeRenderPipelineState(descriptor: desc)
            } catch {
                throw TreeSheetsMetalError.shaderCompilationFailed(error.localizedDescription)
            }
        }

        self.sdfPipeline = try makePipeline(
            vertexName: "ts_sdf_vertex",
            fragmentName: "ts_sdf_fragment",
            label: "TreeSheets.SDFShapePipeline"
        )
        self.monoGlyphPipeline = try makePipeline(
            vertexName: "ts_glyph_vertex",
            fragmentName: "ts_glyph_mono_fragment",
            label: "TreeSheets.MonoGlyphPipeline"
        )
        self.colorGlyphPipeline = try makePipeline(
            vertexName: "ts_glyph_vertex",
            fragmentName: "ts_glyph_color_fragment",
            label: "TreeSheets.ColorGlyphPipeline"
        )
        self.imagePipeline = try makePipeline(
            vertexName: "ts_image_vertex",
            fragmentName: "ts_image_fragment",
            label: "TreeSheets.ImageQuadPipeline"
        )
        self.transitionPipeline = try makePipeline(
            vertexName: "ts_transition_vertex",
            fragmentName: "ts_transition_fragment",
            label: "TreeSheets.HierarchyTransitionPipeline"
        )
    }
}

public enum TreeSheetsMetalShaders {
    public static let mslSource: String = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct MetalUniforms {
        float4 viewportAndPan; // (viewportW, viewportH, panX, panY)
        float4 zoomAndScale;   // (cameraZoom, contentsScale, invertCanvasFlag, 0)
    };

    struct SDFRectInstance {
        float4 rect;         // (x, y, w, h) or (x1, y1, x2, y2)
        float4 fillColor;
        float4 strokeColor;
        float4 shadowColor;
        float4 radii;        // (cornerRadius, strokeWidth, shadowBlur, shadowOffsetY)
        float4 dashAndShape; // (dashOn, dashOff, shapeKind, capStyle)
    };

    struct GlyphInstance {
        float4 rect;
        float4 uvRect;
        float4 color;
    };

    struct ImageQuadInstance {
        float4 rect;
        float4 uvRect;
        float4 params; // (cornerRadius, opacity, 0, 0)
    };

    static inline float2 quadCorner(uint vid) {
        switch (vid) {
            case 0: return float2(0.0, 0.0);
            case 1: return float2(1.0, 0.0);
            case 2: return float2(0.0, 1.0);
            case 3: return float2(0.0, 1.0);
            case 4: return float2(1.0, 0.0);
            default: return float2(1.0, 1.0);
        }
    }

    static inline float4 docToClip(float2 docPos, constant MetalUniforms &u) {
        float zoom = u.zoomAndScale.x;
        float2 pan = u.viewportAndPan.zw;
        float2 viewport = max(float2(1.0, 1.0), u.viewportAndPan.xy);
        float2 screenPos = docPos * zoom + pan;
        float2 ndc = float2(
            (screenPos.x / viewport.x) * 2.0 - 1.0,
            1.0 - (screenPos.y / viewport.y) * 2.0
        );
        return float4(ndc, 0.0, 1.0);
    }

    static inline float3 maybeInvertRGB(float3 rgb, float invertFlag) {
        return (invertFlag > 0.5) ? (float3(1.0) - rgb) : rgb;
    }

    static inline float sdRoundedBox(float2 p, float2 b, float r) {
        float rr = min(r, min(b.x, b.y));
        float2 q = abs(p) - b + rr;
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rr;
    }

    // =========================================================================
    // 1. Instanced Analytical SDF Shape Pipeline
    // =========================================================================

    struct SDFVaryings {
        float4 position [[position]];
        float2 docPos;
        float4 rect;
        float4 fillColor;
        float4 strokeColor;
        float4 shadowColor;
        float4 radii;
        float4 dashAndShape;
        float pxSize;
    };

    vertex SDFVaryings ts_sdf_vertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant SDFRectInstance *instances [[buffer(0)]],
        constant MetalUniforms &uniforms [[buffer(1)]]
    ) {
        SDFRectInstance inst = instances[iid];
        float2 c = quadCorner(vid);
        float px = 1.0 / max(1e-4, uniforms.zoomAndScale.x * uniforms.zoomAndScale.y);
        float kind = inst.dashAndShape.z;

        float2 docPos;
        if (kind > 1.5) {
            // Oriented line segment from rect.xy to rect.zw
            float2 a = inst.rect.xy;
            float2 b = inst.rect.zw;
            float2 delta = b - a;
            float segLen = length(delta);
            float2 dir = (segLen > 1e-5) ? (delta / segLen) : float2(1.0, 0.0);
            float2 perp = float2(-dir.y, dir.x);
            float halfW = 0.5 * max(px, inst.radii.y) + 2.0 * px;
            float ext = (inst.dashAndShape.w > 0.5) ? halfW : (2.0 * px);
            float along = mix(-ext, segLen + ext, c.x);
            float across = mix(-halfW, halfW, c.y);
            docPos = a + dir * along + perp * across;
        } else {
            float expand = 0.5 * inst.radii.y + inst.radii.z * 2.0 + abs(inst.radii.w) + 2.0 * px;
            float2 minP = inst.rect.xy - float2(expand);
            float2 maxP = inst.rect.xy + inst.rect.zw + float2(expand);
            docPos = mix(minP, maxP, c);
        }

        float inv = uniforms.zoomAndScale.z;
        SDFVaryings out;
        out.position = docToClip(docPos, uniforms);
        out.docPos = docPos;
        out.rect = inst.rect;
        out.fillColor = float4(maybeInvertRGB(inst.fillColor.rgb, inv), inst.fillColor.a);
        out.strokeColor = float4(maybeInvertRGB(inst.strokeColor.rgb, inv), inst.strokeColor.a);
        out.shadowColor = inst.shadowColor;
        out.radii = inst.radii;
        out.dashAndShape = inst.dashAndShape;
        out.pxSize = px;
        return out;
    }

    fragment float4 ts_sdf_fragment(SDFVaryings in [[stage_in]]) {
        float px = in.pxSize;
        float kind = in.dashAndShape.z;

        if (kind > 1.5) {
            // Line segment SDF
            float2 a = in.rect.xy;
            float2 b = in.rect.zw;
            float2 delta = b - a;
            float segLen = length(delta);
            float2 dir = (segLen > 1e-5) ? (delta / segLen) : float2(1.0, 0.0);
            float2 rel = in.docPos - a;
            float proj = dot(rel, dir);
            float perpDist = abs(dot(rel, float2(-dir.y, dir.x)));
            float requestedW = max(1e-4, in.radii.y);
            float effectiveW = max(px, requestedW);
            float halfThick = 0.5 * effectiveW;
            float hairlineFade = (requestedW < px) ? clamp(requestedW / px, 0.30, 1.0) : 1.0;

            float d;
            if (in.dashAndShape.w > 0.5) {
                float clamped = clamp(proj, 0.0, segLen);
                d = length(in.docPos - (a + dir * clamped)) - halfThick;
            } else {
                float endDist = max(-proj, proj - segLen);
                d = max(perpDist - halfThick, endDist);
            }

            float dashMask = 1.0;
            if (in.dashAndShape.x > 0.0) {
                float period = max(1e-3, in.dashAndShape.x + in.dashAndShape.y);
                float phase = fmod(max(0.0, proj), period);
                float dDash = max(-phase, phase - in.dashAndShape.x);
                dashMask = 1.0 - smoothstep(-0.5 * px, 0.5 * px, dDash);
            }

            float cov = (1.0 - smoothstep(-0.5 * px, 0.5 * px, d)) * dashMask;
            float4 baseCol = (in.strokeColor.a > 0.0) ? in.strokeColor : in.fillColor;
            float alpha = baseCol.a * cov * hairlineFade;
            return float4(baseCol.rgb * alpha, alpha);
        }

        if (kind > 0.5) {
            // Top-right note corner triangle: vertices (x, y), (x+w, y), (x+w, y+h)
            float2 origin = in.rect.xy;
            float2 size = max(float2(1e-4), in.rect.zw);
            float dTop = origin.y - in.docPos.y;
            float dRight = in.docPos.x - (origin.x + size.x);
            float diagLen = max(1e-4, length(size));
            float2 outwardNormal = float2(-size.y, size.x) / diagLen;
            float dDiag = dot(in.docPos - origin, outwardNormal);
            float dTri = max(max(dTop, dRight), dDiag);
            float cov = 1.0 - smoothstep(-0.5 * px, 0.5 * px, dTri);
            float alpha = in.fillColor.a * cov;
            return float4(in.fillColor.rgb * alpha, alpha);
        }

        // Rounded rectangle with optional soft shadow/glow, fill, and solid/dashed border
        float2 center = in.rect.xy + 0.5 * in.rect.zw;
        float2 halfSize = max(float2(0.0), 0.5 * in.rect.zw);
        float cornerR = max(0.0, in.radii.x);
        float strokeW = max(0.0, in.radii.y);
        float shadowBlur = in.radii.z;
        float shadowOffsetY = in.radii.w;

        float d = sdRoundedBox(in.docPos - center, halfSize, cornerR);

        float dashMask = 1.0;
        if (in.dashAndShape.x > 0.0) {
            float period = max(1e-3, in.dashAndShape.x + in.dashAndShape.y);
            float coord = abs(in.docPos.x + in.docPos.y);
            float phase = fmod(coord, period);
            float dDash = max(-phase, phase - in.dashAndShape.x);
            dashMask = 1.0 - smoothstep(-0.5 * px, 0.5 * px, dDash);
        }

        float4 acc = float4(0.0);
        if (in.shadowColor.a > 0.0 && shadowBlur > 0.0) {
            float dShadow = sdRoundedBox(
                in.docPos - float2(center.x, center.y + shadowOffsetY),
                halfSize,
                cornerR
            );
            float blur = max(px, shadowBlur);
            float shadowCov = 1.0 - smoothstep(-blur, blur, dShadow);
            float sa = in.shadowColor.a * shadowCov;
            acc = float4(in.shadowColor.rgb * sa, sa);
        }

        if (in.fillColor.a > 0.0) {
            float fillCov = 1.0 - smoothstep(-0.5 * px, 0.5 * px, d);
            float fa = in.fillColor.a * fillCov * ((strokeW <= 0.0) ? dashMask : 1.0);
            float4 fPremul = float4(in.fillColor.rgb * fa, fa);
            acc = fPremul + acc * (1.0 - fPremul.a);
        }

        if (strokeW > 0.0 && in.strokeColor.a > 0.0) {
            float hw = 0.5 * strokeW;
            float strokeCov = (1.0 - smoothstep(hw - 0.5 * px, hw + 0.5 * px, abs(d))) * dashMask;
            float sa = in.strokeColor.a * strokeCov;
            float4 sPremul = float4(in.strokeColor.rgb * sa, sa);
            acc = sPremul + acc * (1.0 - sPremul.a);
        }

        return acc;
    }

    // =========================================================================
    // 2. Instanced Glyph Pipeline (Monochrome r8Unorm & Color bgra8Unorm)
    // =========================================================================

    struct GlyphVaryings {
        float4 position [[position]];
        float2 uv;
        float4 color;
    };

    vertex GlyphVaryings ts_glyph_vertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant GlyphInstance *instances [[buffer(0)]],
        constant MetalUniforms &uniforms [[buffer(1)]]
    ) {
        GlyphInstance inst = instances[iid];
        float2 c = quadCorner(vid);
        float2 docPos = inst.rect.xy + c * inst.rect.zw;
        float inv = uniforms.zoomAndScale.z;

        GlyphVaryings out;
        out.position = docToClip(docPos, uniforms);
        out.uv = mix(inst.uvRect.xy, inst.uvRect.zw, c);
        out.color = float4(maybeInvertRGB(inst.color.rgb, inv), inst.color.a);
        return out;
    }

    fragment float4 ts_glyph_mono_fragment(
        GlyphVaryings in [[stage_in]],
        texture2d<float> glyphAtlas [[texture(0)]]
    ) {
        constexpr sampler glyphSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float rawCov = clamp(glyphAtlas.sample(glyphSampler, in.uv).r, 0.0, 1.0);
        // Gamma-balanced stem contrast: preserves razor-sharp dark-on-light stems while boosting
        // light-on-dark mid-tone coverage so thin CJK strokes on dark/inverted backgrounds never wash out.
        float lum = clamp(dot(in.color.rgb, float3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
        float gamma = mix(0.96, 0.70, lum);
        float coverage = (rawCov <= 0.0 || rawCov >= 1.0) ? rawCov : pow(rawCov, gamma);
        float alpha = in.color.a * coverage;
        return float4(in.color.rgb * alpha, alpha);
    }

    fragment float4 ts_glyph_color_fragment(
        GlyphVaryings in [[stage_in]],
        texture2d<float> emojiAtlas [[texture(0)]]
    ) {
        // Color Emoji stay in natural full-color premultiplied sRGB even on inverted/dark canvases.
        constexpr sampler glyphSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float4 premulTexel = emojiAtlas.sample(glyphSampler, in.uv);
        return premulTexel * in.color.a;
    }

    // =========================================================================
    // 3. Instanced Picture Pipeline (Rounded SDF Clip + Trilinear Mipmap)
    // =========================================================================

    struct ImageVaryings {
        float4 position [[position]];
        float2 uv;
        float2 localPos;
        float2 halfSize;
        float cornerRadius;
        float opacity;
        float pxSize;
    };

    vertex ImageVaryings ts_image_vertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant ImageQuadInstance *instances [[buffer(0)]],
        constant MetalUniforms &uniforms [[buffer(1)]]
    ) {
        ImageQuadInstance inst = instances[iid];
        float2 c = quadCorner(vid);
        float2 docPos = inst.rect.xy + c * inst.rect.zw;
        float2 center = inst.rect.xy + 0.5 * inst.rect.zw;
        float px = 1.0 / max(1e-4, uniforms.zoomAndScale.x * uniforms.zoomAndScale.y);

        ImageVaryings out;
        out.position = docToClip(docPos, uniforms);
        out.uv = mix(inst.uvRect.xy, inst.uvRect.zw, c);
        out.localPos = docPos - center;
        out.halfSize = max(float2(0.0), 0.5 * inst.rect.zw);
        out.cornerRadius = max(0.0, inst.params.x);
        out.opacity = clamp(inst.params.y, 0.0, 1.0);
        out.pxSize = px;
        return out;
    }

    fragment float4 ts_image_fragment(
        ImageVaryings in [[stage_in]],
        texture2d<float> photoTex [[texture(0)]]
    ) {
        constexpr sampler photoSampler(
            mag_filter::linear,
            min_filter::linear,
            mip_filter::linear,
            address::clamp_to_edge
        );
        float4 premulTexel = photoTex.sample(photoSampler, in.uv);
        float clipCov = 1.0;
        if (in.cornerRadius > 0.0) {
            float d = sdRoundedBox(in.localPos, in.halfSize, in.cornerRadius);
            clipCov = 1.0 - smoothstep(-0.5 * in.pxSize, 0.5 * in.pxSize, d);
        }
        return premulTexel * (clipCov * in.opacity);
    }

    // =========================================================================
    // 4. 120Hz Hierarchy Transition Compositor (Dual-Layer Morph + Focus Ring)
    // =========================================================================

    struct TransitionCompositeUniforms {
        float4 viewportAndFlags;   // (vw, vh, outgoingDim, incomingOnTopFlag)
        float4 outgoingTransform;  // (scale, offsetX, offsetY, opacity)
        float4 incomingTransform;  // (scale, offsetX, offsetY, opacity)
        float4 focusRingRect;      // (x, y, w, h) in viewport points
        float4 focusRingStyle;     // (cornerRadius, strokeWidth, opacity, contentsScale)
        float4 focusRingColor;     // straight RGBA
        float4 backdropColor;      // straight RGBA
        float4 timing;             // (linearProgress, easedProgress, 0, 0)
        float4 parentHeroRect;     // (hx, hy, hw, hh)
        float4 childContentRect;   // (cx, cy, cw, ch)
        float4 heroBoxRect;        // (bx, by, bw, bh)
        float4 gatherMotion;       // (enabled, neighborGap, neighborSpreadScale, neighborBlurRadius)
        float4 gatherVisual;       // (neighborOpacity, heroChildMix, cardShadowOpacity, cardCornerRadius)
    };

    struct TransitionVaryings {
        float4 position [[position]];
        float2 viewPos; // top-left viewport points
    };

    vertex TransitionVaryings ts_transition_vertex(
        uint vid [[vertex_id]],
        constant TransitionCompositeUniforms &u [[buffer(0)]]
    ) {
        float2 c = quadCorner(vid);
        TransitionVaryings out;
        out.position = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
        out.viewPos = c * u.viewportAndFlags.xy;
        return out;
    }

    static inline float4 sampleTransformedLayer(
        texture2d<float> tex,
        sampler s,
        float2 viewPos,
        float2 viewportSize,
        float4 transform,
        float dimAmount
    ) {
        float scale = max(1e-4, transform.x);
        float2 offset = transform.yz;
        float opacity = clamp(transform.w, 0.0, 1.0);
        if (opacity <= 0.001) {
            return float4(0.0);
        }
        float2 srcPos = (viewPos - offset) / scale;
        float2 uv = srcPos / max(float2(1.0), viewportSize);
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
            return float4(0.0);
        }
        // Soft 1.5pt edge feather when layer shrinks inside the viewport so edges stay crisp & silky.
        float2 edgeDist = min(srcPos, viewportSize - srcPos);
        float edgeMask = smoothstep(0.0, 1.5, min(edgeDist.x, edgeDist.y));
        float4 sampled = tex.sample(s, uv);
        if (dimAmount > 0.001) {
            sampled.rgb *= (1.0 - clamp(dimAmount, 0.0, 0.85));
        }
        return sampled * (opacity * edgeMask);
    }

    static inline float4 sampleSurroundingsBlurred(
        texture2d<float> parentTex,
        sampler s,
        float2 q,
        float2 vp,
        float4 heroRect,
        float blurRadius
    ) {
        float2 uv = q / max(float2(1.0), vp);
        float4 center = parentTex.sample(s, uv);
        if (blurRadius <= 0.25) {
            return center;
        }
        // 9-tap circular Gaussian-weighted blur on surrounding neighbor cells, skipping hero interior taps
        // so the focused cell never bleeds onto retreating/converging neighbors.
        constexpr float2 dirs[8] = {
            float2( 1.0,  0.0), float2(-1.0,  0.0),
            float2( 0.0,  1.0), float2( 0.0, -1.0),
            float2( 0.70710678,  0.70710678), float2(-0.70710678,  0.70710678),
            float2( 0.70710678, -0.70710678), float2(-0.70710678, -0.70710678)
        };
        float4 sum = center * 0.28;
        float weightSum = 0.28;
        float2 hx = float2(heroRect.x, heroRect.x + heroRect.z);
        float2 hy = float2(heroRect.y, heroRect.y + heroRect.w);
        for (int i = 0; i < 8; i++) {
            float2 tp = q + dirs[i] * blurRadius;
            if (tp.x < 0.0 || tp.x > vp.x || tp.y < 0.0 || tp.y > vp.y) {
                continue;
            }
            bool insideHero = (tp.x > hx.x && tp.x < hx.y && tp.y > hy.x && tp.y < hy.y);
            if (insideHero) {
                continue;
            }
            sum += parentTex.sample(s, tp / max(float2(1.0), vp)) * 0.09;
            weightSum += 0.09;
        }
        return sum / max(0.001, weightSum);
    }

    static inline float4 renderSpatialGatherFrame(
        float2 viewPos,
        constant TransitionCompositeUniforms &u,
        texture2d<float> parentTex,
        texture2d<float> childTex,
        sampler s
    ) {
        float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
        float px = 1.0 / max(1.0, u.focusRingStyle.w);
        float4 acc = float4(u.backdropColor.rgb, 1.0);

        float4 H = u.parentHeroRect;
        float4 C = u.childContentRect;
        float4 B = u.heroBoxRect;

        float gap = max(0.0, u.gatherMotion.y);
        float spreadScale = max(0.0, u.gatherMotion.z);
        float blurRadius = max(0.0, u.gatherMotion.w);
        float neighborOpacity = clamp(u.gatherVisual.x, 0.0, 1.0);
        float heroChildMix = clamp(u.gatherVisual.y, 0.0, 1.0);
        float cardShadowOpacity = clamp(u.gatherVisual.z, 0.0, 1.0);
        float cardRadius = max(0.0, u.gatherVisual.w);

        float2 bCenter = B.xy + 0.5 * B.zw;
        float2 bHalf = 0.5 * B.zw;
        float2 hCenter = H.xy + 0.5 * H.zw;
        float2 cCenter = C.xy + 0.5 * C.zw;

        // 1. Surrounding Neighbor Cells Layer (physically pushed outward on Zoom In / gathered inward on Zoom Out)
        if (neighborOpacity > 0.001) {
            float gx0 = B.x - gap;
            float gx1 = B.x + B.z + gap;
            float gy0 = B.y - gap;
            float gy1 = B.y + B.w + gap;
            float dGap = sdRoundedBox(viewPos - bCenter, bHalf + float2(gap), gap > 0.5 ? cardRadius : 0.0);

            if (dGap >= -px) {
                float invScale = 1.0 / (1.0 + spreadScale);
                float2 q;

                if (viewPos.x < gx0) {
                    q.x = H.x - (gx0 - viewPos.x) * invScale;
                } else if (viewPos.x > gx1) {
                    q.x = (H.x + H.z) + (viewPos.x - gx1) * invScale;
                } else {
                    float uNorm = (viewPos.x - bCenter.x) / max(1.0, (gx1 - gx0) * 0.5);
                    q.x = hCenter.x + uNorm * (H.z * 0.5) * invScale;
                }

                if (viewPos.y < gy0) {
                    q.y = H.y - (gy0 - viewPos.y) * invScale;
                } else if (viewPos.y > gy1) {
                    q.y = (H.y + H.w) + (viewPos.y - gy1) * invScale;
                } else {
                    float vNorm = (viewPos.y - bCenter.y) / max(1.0, (gy1 - gy0) * 0.5);
                    q.y = hCenter.y + vNorm * (H.w * 0.5) * invScale;
                }

                if (q.x >= 0.0 && q.x <= vp.x && q.y >= 0.0 && q.y <= vp.y) {
                    float4 surround = sampleSurroundingsBlurred(parentTex, s, q, vp, H, blurRadius);
                    float dimAmt = clamp(u.viewportAndFlags.z, 0.0, 0.65);
                    if (dimAmt > 0.001) {
                        surround.rgb *= (1.0 - dimAmt);
                    }
                    // Feather outer canvas edge + inner cutout edge (zero seam and exact 1:1 viewport edge identity when undispersed)
                    float2 vpEdge = min(q, vp - q);
                    float outerMask = (gap < 0.5 && spreadScale < 0.001)
                        ? 1.0
                        : smoothstep(0.0, 1.5, min(vpEdge.x, vpEdge.y));
                    float innerMask = (gap < 0.5) ? 1.0 : smoothstep(0.0, 1.5, dGap);
                    float a = neighborOpacity * outerMask * innerMask;
                    float4 sPremul = float4(surround.rgb * a, a);
                    acc = sPremul + acc * (1.0 - sPremul.a);
                }
            }
        }

        // 2. Elevated Hero Card Shadow + Aspect-Preserving Clipped Hero Morph Layer (`B`)
        float dCard = sdRoundedBox(viewPos - bCenter, bHalf, cardRadius);
        if (cardShadowOpacity > 0.001 && dCard > 0.0) {
            float shadowAlpha = exp(-dCard * 0.085) * cardShadowOpacity;
            float4 shadowPremul = float4(0.0, 0.0, 0.0, shadowAlpha);
            acc = shadowPremul + acc * (1.0 - shadowPremul.a);
        }

        float cardMask = (gap < 0.5 && cardShadowOpacity < 0.005)
            ? step(dCard, 0.0)
            : (1.0 - smoothstep(-0.5 * px, 0.5 * px, dCard));

        if (cardMask > 0.001) {
            // Aspect-preserving sampling for BOTH parent hero cell and expanded child level:
            // never squashes text or grid proportions, and hits exact 1:1 identity at B == H and B == C!
            float sParent = max(0.12, max(B.z / max(1.0, H.z), B.w / max(1.0, H.w)));
            float2 pSrc = hCenter + (viewPos - bCenter) / sParent;
            float4 parentSample = parentTex.sample(s, clamp(pSrc / vp, float2(0.0), float2(1.0)));

            float sChild = max(0.12, max(B.z / max(1.0, C.z), B.w / max(1.0, C.w)));
            float2 cSrc = cCenter + (viewPos - bCenter) / sChild;
            float4 childSample = childTex.sample(s, clamp(cSrc / vp, float2(0.0), float2(1.0)));

            float4 heroColor = mix(parentSample, childSample, heroChildMix);
            float4 hPremul = float4(heroColor.rgb * cardMask, cardMask);
            acc = hPremul + acc * (1.0 - hPremul.a);
        }

        return acc;
    }

    static inline float4 renderSmoothCameraZoomFrame(
        float2 viewPos,
        constant TransitionCompositeUniforms &u,
        texture2d<float> parentTex,
        float4 parentTransform,
        texture2d<float> childTex,
        float4 childTransform,
        sampler s
    ) {
        float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
        float4 acc = float4(u.backdropColor.rgb, 1.0);

        float pScale = max(1e-4, parentTransform.x);
        float2 pOff = parentTransform.yz;
        float pOpacity = clamp(parentTransform.w, 0.0, 1.0);
        if (pOpacity > 0.001) {
            float2 pSrc = (viewPos - pOff) / pScale;
            float2 pUV = pSrc / vp;
            if (pUV.x >= 0.0 && pUV.x <= 1.0 && pUV.y >= 0.0 && pUV.y <= 1.0) {
                float4 pSample = parentTex.sample(s, pUV);
                float pEdgeMask = 1.0;
                if (abs(pScale - 1.0) > 0.001 || length(pOff) > 0.25) {
                    float2 edgeDist = min(pSrc, vp - pSrc);
                    pEdgeMask = smoothstep(0.0, 1.0, min(edgeDist.x, edgeDist.y));
                }
                float a = pOpacity * pEdgeMask;
                acc = float4(mix(acc.rgb, pSample.rgb, a), 1.0);
            }
        }

        float cScale = max(1e-4, childTransform.x);
        float2 cOff = childTransform.yz;
        float cOpacity = clamp(childTransform.w, 0.0, 1.0);
        if (cOpacity > 0.001) {
            float2 cSrc = (viewPos - cOff) / cScale;
            float2 cUV = cSrc / vp;
            if (cUV.x >= 0.0 && cUV.x <= 1.0 && cUV.y >= 0.0 && cUV.y <= 1.0) {
                float4 cSample = childTex.sample(s, cUV);
                float2 cMin = u.childContentRect.xy;
                float2 cMax = u.childContentRect.xy + u.childContentRect.zw;
                float2 insideDist = min(cSrc - cMin, cMax - cSrc);
                float px = 1.0 / max(1.0, u.focusRingStyle.w * cScale);
                float rectMask = smoothstep(-px, px, min(insideDist.x, insideDist.y));
                float unclippedMix = clamp(u.gatherVisual.x, 0.0, 1.0);
                float clipMask = mix(rectMask, 1.0, unclippedMix);
                float a = cOpacity * clipMask;
                acc = float4(mix(acc.rgb, cSample.rgb, a), 1.0);
            }
        }

        return acc;
    }

    fragment float4 ts_transition_fragment(
        TransitionVaryings in [[stage_in]],
        constant TransitionCompositeUniforms &u [[buffer(0)]],
        texture2d<float> outgoingTex [[texture(0)]],
        texture2d<float> incomingTex [[texture(1)]]
    ) {
        constexpr sampler layerSampler(
            mag_filter::linear,
            min_filter::linear,
            address::clamp_to_edge
        );

        float2 vp = u.viewportAndFlags.xy;
        float4 acc = float4(u.backdropColor.rgb, 1.0);

        if (u.gatherMotion.x > 1.5) {
            // Unified 120Hz Smooth Continuous Camera Zoom pass (方案 A):
            // On Zoom In (`incomingOnTop > 0.5`): outgoing = parent, incoming = child.
            // On Zoom Out (`incomingOnTop <= 0.5`): incoming = parent, outgoing = child.
            if (u.viewportAndFlags.w > 0.5) {
                acc = renderSmoothCameraZoomFrame(
                    in.viewPos, u,
                    outgoingTex, u.outgoingTransform,
                    incomingTex, u.incomingTransform,
                    layerSampler
                );
            } else {
                acc = renderSmoothCameraZoomFrame(
                    in.viewPos, u,
                    incomingTex, u.incomingTransform,
                    outgoingTex, u.outgoingTransform,
                    layerSampler
                );
            }
        } else if (u.gatherMotion.x > 0.5) {
            // True Split-Surroundings Spatial Gather & Disperse pass:
            // On Zoom In (`incomingOnTop > 0.5`): outgoing = parent, incoming = child.
            // On Zoom Out (`incomingOnTop <= 0.5`): incoming = parent, outgoing = child.
            if (u.viewportAndFlags.w > 0.5) {
                acc = renderSpatialGatherFrame(in.viewPos, u, outgoingTex, incomingTex, layerSampler);
            } else {
                acc = renderSpatialGatherFrame(in.viewPos, u, incomingTex, outgoingTex, layerSampler);
            }
        } else {
            float4 outLayer = sampleTransformedLayer(
                outgoingTex,
                layerSampler,
                in.viewPos,
                vp,
                u.outgoingTransform,
                u.viewportAndFlags.z
            );
            float4 inLayer = sampleTransformedLayer(
                incomingTex,
                layerSampler,
                in.viewPos,
                vp,
                u.incomingTransform,
                0.0
            );

            if (u.viewportAndFlags.w > 0.5) {
                // Zoom In / Lateral: incoming hero layer expands smoothly ON TOP of outgoing parent.
                acc = outLayer + acc * (1.0 - outLayer.a);
                acc = inLayer + acc * (1.0 - inLayer.a);
            } else {
                // Zoom Out: outgoing deep level shrinks cleanly INTO its exact slot on top of incoming parent.
                acc = inLayer + acc * (1.0 - inLayer.a);
                acc = outLayer + acc * (1.0 - outLayer.a);
            }
        }

        // Animated translucent spatial focus ring tracing sourceRect -> targetRect.
        float ringOpacity = clamp(u.focusRingStyle.z, 0.0, 1.0);
        if (ringOpacity > 0.001 && u.focusRingRect.z > 1.0 && u.focusRingRect.w > 1.0) {
            float2 center = u.focusRingRect.xy + 0.5 * u.focusRingRect.zw;
            float2 halfSize = 0.5 * u.focusRingRect.zw;
            float radius = clamp(u.focusRingStyle.x, 0.0, min(halfSize.x, halfSize.y));
            float strokeW = max(1.0, u.focusRingStyle.y);
            float px = 1.0 / max(1.0, u.focusRingStyle.w);
            float d = sdRoundedBox(in.viewPos - center, halfSize, radius);

            // Soft outer halo for spatial depth clarity
            float halo = exp(-max(0.0, d) * 0.22) * (1.0 - smoothstep(-2.0, 0.0, d)) * 0.26;
            float hw = 0.5 * strokeW;
            float strokeCov = 1.0 - smoothstep(hw - 0.5 * px, hw + 0.5 * px, abs(d));
            float a = clamp((strokeCov + halo) * ringOpacity * u.focusRingColor.a, 0.0, 1.0);
            float4 ringPremul = float4(u.focusRingColor.rgb * a, a);
            acc = ringPremul + acc * (1.0 - ringPremul.a);
        }

        return float4(acc.rgb, 1.0);
    }
    """#

    /// Shared MSL prelude automatically prepended to custom `.metal` transition fragment plugins
    /// when their source omits `#include <metal_stdlib>`.
    public static let customTransitionPrelude: String = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct TransitionCompositeUniforms {
        float4 viewportAndFlags;   // (vw, vh, outgoingDim, incomingOnTopFlag)
        float4 outgoingTransform;  // (scale, offsetX, offsetY, opacity)
        float4 incomingTransform;  // (scale, offsetX, offsetY, opacity)
        float4 focusRingRect;      // (x, y, w, h) in viewport points
        float4 focusRingStyle;     // (cornerRadius, strokeWidth, opacity, contentsScale)
        float4 focusRingColor;     // straight RGBA
        float4 backdropColor;      // straight RGBA
        float4 timing;             // (linearProgress, easedProgress, 0, 0)
        float4 parentHeroRect;     // (hx, hy, hw, hh)
        float4 childContentRect;   // (cx, cy, cw, ch)
        float4 heroBoxRect;        // (bx, by, bw, bh)
        float4 gatherMotion;       // (enabled, neighborGap, neighborSpreadScale, neighborBlurRadius)
        float4 gatherVisual;       // (neighborOpacity, heroChildMix, cardShadowOpacity, cardCornerRadius)
    };

    struct TransitionVaryings {
        float4 position [[position]];
        float2 viewPos;
    };

    static inline float sdRoundedBox(float2 p, float2 b, float r) {
        float rr = min(r, min(b.x, b.y));
        float2 q = abs(p) - b + rr;
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rr;
    }

    static inline float4 sampleTransformedLayer(
        texture2d<float> tex,
        sampler s,
        float2 viewPos,
        float2 viewportSize,
        float4 transform,
        float dimAmount
    ) {
        float scale = max(1e-4, transform.x);
        float2 offset = transform.yz;
        float opacity = clamp(transform.w, 0.0, 1.0);
        if (opacity <= 0.001) {
            return float4(0.0);
        }
        float2 srcPos = (viewPos - offset) / scale;
        float2 uv = srcPos / max(float2(1.0), viewportSize);
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
            return float4(0.0);
        }
        float2 edgeDist = min(srcPos, viewportSize - srcPos);
        float edgeMask = smoothstep(0.0, 1.5, min(edgeDist.x, edgeDist.y));
        float4 sampled = tex.sample(s, uv);
        if (dimAmount > 0.001) {
            sampled.rgb *= (1.0 - clamp(dimAmount, 0.0, 0.85));
        }
        return sampled * (opacity * edgeMask);
    }
    """#

    // MARK: - Live Custom Transition MSL Compile Validation & Caching

    private struct CustomShaderValidationCacheKey: Hashable {
        let deviceRegistryID: UInt64
        let sourceHash: UInt64
        let sourceLength: Int
        let entryPoint: String
    }

    private final class CustomShaderValidationCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [CustomShaderValidationCacheKey: String?] = [:]

        func lookup(_ key: CustomShaderValidationCacheKey) -> String?? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func store(_ result: String?, for key: CustomShaderValidationCacheKey) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= 256 {
                entries.removeAll(keepingCapacity: true)
            }
            entries[key] = result
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll(keepingCapacity: false)
        }
    }

    private static let customShaderValidationCache = CustomShaderValidationCache()

    private static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash
    }

    /// Assembles the exact Metal Shading Language source compiled by `TreeSheetsMetalRenderer`
    /// for custom `.metal` transition fragment plugins, automatically prepending `customTransitionPrelude`
    /// whenever the raw source omits `#include <metal_stdlib>`.
    public static func assembledCustomTransitionShaderSource(_ rawSource: String) -> String {
        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("#include <metal_stdlib>") {
            return rawSource
        }
        return customTransitionPrelude + "\n" + rawSource
    }

    /// Clears the in-memory MSL validation cache (primarily for unit tests).
    public static func clearCustomTransitionShaderValidationCache() {
        customShaderValidationCache.clear()
    }

    /// Validates a custom `.metal` transition fragment shader against `device` using the exact same
    /// prelude assembly and entry-point check as `TreeSheetsMetalRenderer.compileCustomTransitionPipeline(for:)`.
    /// Results are cached by `(deviceRegistryID, FNV-1a(source), byteLength, entryPoint)` so unchanged
    /// `.metal` files do not recompile on unrelated plugin reloads while edits re-validate immediately.
    ///
    /// - Returns: `nil` when valid (or when `device == nil` in a GPU-less environment), or a concise,
    ///   actionable compiler/entry-point diagnostic message.
    public static func validateCustomTransitionShader(
        source rawSource: String,
        entryPoint rawEntryPoint: String,
        device: MTLDevice? = MTLCreateSystemDefaultDevice()
    ) -> String? {
        let trimmedSource = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSource.isEmpty else {
            return "Custom transition shader source is empty."
        }
        let entryPoint = rawEntryPoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entryPoint.isEmpty else {
            return "Missing custom transition fragment function name."
        }
        guard let device else {
            // Gracefully skip GPU compilation when no Metal device is available.
            return nil
        }

        let cacheKey = CustomShaderValidationCacheKey(
            deviceRegistryID: device.registryID,
            sourceHash: fnv1a64(rawSource),
            sourceLength: rawSource.utf8.count,
            entryPoint: entryPoint
        )
        if let cached = customShaderValidationCache.lookup(cacheKey) {
            return cached
        }

        let fullSource = assembledCustomTransitionShaderSource(rawSource)
        do {
            let options = MTLCompileOptions()
            let library = try device.makeLibrary(source: fullSource, options: options)
            guard let fragFn = library.makeFunction(name: entryPoint) else {
                let available = library.functionNames.sorted()
                let hint = available.isEmpty
                    ? "no compiled functions found"
                    : "available: \(available.joined(separator: ", "))"
                let message = "Missing custom transition fragment function '\(entryPoint)' (\(hint))."
                customShaderValidationCache.store(message, for: cacheKey)
                return message
            }
            guard fragFn.functionType == .fragment else {
                let message = "Entry point '\(entryPoint)' is not a Metal fragment function."
                customShaderValidationCache.store(message, for: cacheKey)
                return message
            }
            customShaderValidationCache.store(nil, for: cacheKey)
            return nil
        } catch {
            let message = conciseShaderCompilerError(error.localizedDescription)
            customShaderValidationCache.store(message, for: cacheKey)
            return message
        }
    }

    private static func conciseShaderCompilerError(_ raw: String) -> String {
        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let firstErrorLine = lines.first(where: { $0.localizedCaseInsensitiveContains("error:") }) {
            return firstErrorLine
        }
        if let firstLine = lines.first, !firstLine.isEmpty {
            return firstLine
        }
        return "Metal shader compilation failed."
    }
}
