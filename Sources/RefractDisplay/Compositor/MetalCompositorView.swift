import Foundation
import AppKit
import QuartzCore
import CoreVideo
import Metal
import simd

struct CompositorConfig {
    var preset: DisplayPreset = DisplayPreset.builtInPresets[0]
    var bezelGapPixels: Float = 10.0
}

private struct QuadVertex {
    var position: SIMD2<Float>
    var texCoord: SIMD2<Float>
}

private struct Scale1DUniforms {
    var dstLengthPx: Float
    var pad: Float = 0
}

private struct PlaceholderUniforms {
    var fillColor: SIMD4<Float>
    var borderColor: SIMD4<Float>
    var slotSizePx: SIMD2<Float>
    var borderWidthPx: Float
    var pad: Float = 0
}

private let kMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexIn {
    float2 position;
    float2 texCoord;
};

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VertexOut quad_vertex(const device VertexIn *vertices [[buffer(0)]],
                             uint vid [[vertex_id]]) {
    VertexOut out;
    out.position = float4(vertices[vid].position, 0.0, 1.0);
    out.texCoord = vertices[vid].texCoord;
    return out;
}

struct Scale1DUniforms {
    float dstLengthPx;
    float pad;
};

// Fast sin()-free Catmull-Rom cubic kernel (support [-2, 2], crisp negative lobe matching Lanczos-2)
static inline float catmullRom(float x) {
    float ax = fabs(x);
    if (ax < 1.0f) {
        return ((1.5f * ax - 2.5f) * ax) * ax + 1.0f;
    }
    if (ax < 2.0f) {
        return (((-0.5f * ax + 2.5f) * ax) - 4.0f) * ax + 2.0f;
    }
    return 0.0f;
}

fragment float4 quad_fragment_simple(VertexOut in [[stage_in]],
                                     texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    return tex.sample(s, in.texCoord);
}

// Pass 1: 1D Horizontal exact-texel Catmull-Rom (blur=0.80) + anti-ringing
fragment float4 scale_horiz_fragment(VertexOut in [[stage_in]],
                                     texture2d<float> tex [[texture(0)]],
                                     constant Scale1DUniforms &u [[buffer(0)]]) {
    float srcW = float(tex.get_width());
    float dstW = max(u.dstLengthPx, 1.0f);
    float ratio = srcW / dstW;
    constexpr float blur = 0.80f;
    float filterW = max(ratio, 1.0f) * blur;
    float invW = 1.0f / filterW;
    float halfSpan = min(2.0f * filterW, 10.0f);

    float srcX = in.texCoord.x * srcW - 0.5f;
    int minX = max(0, int(ceil(srcX - halfSpan)));
    int maxX = min(int(tex.get_width()) - 1, int(floor(srcX + halfSpan)));
    uint py = min(uint(in.position.y), tex.get_height() - 1);

    float3 sumColor = float3(0.0f);
    float sumWeight = 0.0f;
    float3 minCore = float3(1.0f);
    float3 maxCore = float3(0.0f);
    bool hasCore = false;

    for (int x = minX; x <= maxX; ++x) {
        float d = (float(x) - srcX) * invW;
        float w = catmullRom(d);
        float3 c = tex.read(uint2(uint(x), py)).rgb;
        sumColor += c * w;
        sumWeight += w;
        if (fabs(d) <= 1.0f) {
            minCore = min(minCore, c);
            maxCore = max(maxCore, c);
            hasCore = true;
        }
    }

    float3 filtered = sumColor / max(sumWeight, 1e-5f);
    if (hasCore) {
        filtered = mix(filtered, clamp(filtered, minCore, maxCore), 0.8f);
    }
    return float4(saturate(filtered), 1.0f);
}

// Pass 2: 1D Vertical exact-texel Catmull-Rom (blur=0.80) + anti-ringing into cached dstW x dstH texture
fragment float4 scale_vert_fragment(VertexOut in [[stage_in]],
                                    texture2d<float> tex [[texture(0)]],
                                    constant Scale1DUniforms &u [[buffer(0)]]) {
    float srcH = float(tex.get_height());
    float dstH = max(u.dstLengthPx, 1.0f);
    float ratio = srcH / dstH;
    constexpr float blur = 0.80f;
    float filterH = max(ratio, 1.0f) * blur;
    float invH = 1.0f / filterH;
    float halfSpan = min(2.0f * filterH, 10.0f);

    float srcY = in.texCoord.y * srcH - 0.5f;
    int minY = max(0, int(ceil(srcY - halfSpan)));
    int maxY = min(int(tex.get_height()) - 1, int(floor(srcY + halfSpan)));
    uint px = min(uint(in.position.x), tex.get_width() - 1);

    float3 sumColor = float3(0.0f);
    float sumWeight = 0.0f;
    float3 minCore = float3(1.0f);
    float3 maxCore = float3(0.0f);
    bool hasCore = false;

    for (int y = minY; y <= maxY; ++y) {
        float d = (float(y) - srcY) * invH;
        float w = catmullRom(d);
        float3 c = tex.read(uint2(px, uint(y))).rgb;
        sumColor += c * w;
        sumWeight += w;
        if (fabs(d) <= 1.0f) {
            minCore = min(minCore, c);
            maxCore = max(maxCore, c);
            hasCore = true;
        }
    }

    float3 filtered = sumColor / max(sumWeight, 1e-5f);
    if (hasCore) {
        filtered = mix(filtered, clamp(filtered, minCore, maxCore), 0.8f);
    }
    return float4(saturate(filtered), 1.0f);
}

struct PlaceholderUniforms {
    float4 fillColor;
    float4 borderColor;
    float2 slotSizePx;
    float borderWidthPx;
    float pad;
};

fragment float4 placeholder_fragment(VertexOut in [[stage_in]],
                                     constant PlaceholderUniforms &u [[buffer(0)]]) {
    float2 distPx = min(in.texCoord, 1.0 - in.texCoord) * u.slotSizePx;
    float border = (distPx.x < u.borderWidthPx || distPx.y < u.borderWidthPx) ? 1.0 : 0.0;
    return mix(u.fillColor, u.borderColor, border);
}
"""

private struct SlotScaleCache {
    let horizTex: MTLTexture
    let scaledTex: MTLTexture
    let srcW: Int
    let srcH: Int
    let dstW: Int
    let dstH: Int
    var lastFrameID: UInt64
}

final class MetalCompositorRenderer {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let simpleTexturePipeline: MTLRenderPipelineState
    private let scaleHorizPipeline: MTLRenderPipelineState
    private let scaleVertPipeline: MTLRenderPipelineState
    private let placeholderPipeline: MTLRenderPipelineState
    private let frameStore: FrameStore
    private let useHighQualityScaling: Bool
    private var scaleCache: [Int: SlotScaleCache] = [:]

    init?(
        device: MTLDevice,
        frameStore: FrameStore,
        useHighQualityScaling: Bool = true
    ) {
        guard let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.frameStore = frameStore
        self.useHighQualityScaling = useHighQualityScaling

        do {
            let library = try device.makeLibrary(source: kMetalShaderSource, options: nil)
            guard let vFunc = library.makeFunction(name: "quad_vertex"),
                  let simpleFunc = library.makeFunction(name: "quad_fragment_simple"),
                  let horizFunc = library.makeFunction(name: "scale_horiz_fragment"),
                  let vertFunc = library.makeFunction(name: "scale_vert_fragment"),
                  let pFunc = library.makeFunction(name: "placeholder_fragment") else {
                return nil
            }

            func makePipeline(_ frag: MTLFunction) throws -> MTLRenderPipelineState {
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vFunc
                desc.fragmentFunction = frag
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                return try device.makeRenderPipelineState(descriptor: desc)
            }

            self.simpleTexturePipeline = try makePipeline(simpleFunc)
            self.scaleHorizPipeline = try makePipeline(horizFunc)
            self.scaleVertPipeline = try makePipeline(vertFunc)
            self.placeholderPipeline = try makePipeline(pFunc)
        } catch {
            AppLogger.log("Metal pipeline error: \(error.localizedDescription)")
            return nil
        }
    }

    private func obtainScaleCache(slotIndex: Int, srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> SlotScaleCache? {
        if let existing = scaleCache[slotIndex],
           existing.srcW == srcW, existing.srcH == srcH,
           existing.dstW == dstW, existing.dstH == dstH {
            return existing
        }
        func makePrivateTexture(w: Int, h: Int) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: w,
                height: h,
                mipmapped: false
            )
            desc.storageMode = .private
            desc.usage = [.renderTarget, .shaderRead]
            return device.makeTexture(descriptor: desc)
        }
        guard let hTex = makePrivateTexture(w: dstW, h: srcH),
              let sTex = makePrivateTexture(w: dstW, h: dstH) else {
            return nil
        }
        let entry = SlotScaleCache(
            horizTex: hTex,
            scaledTex: sTex,
            srcW: srcW,
            srcH: srcH,
            dstW: dstW,
            dstH: dstH,
            lastFrameID: 0
        )
        scaleCache[slotIndex] = entry
        return entry
    }

    func render(
        into drawable: CAMetalDrawable,
        drawableSize: CGSize,
        backingScale: Float,
        config: CompositorConfig
    ) {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        let canvasW = max(1.0, Float(drawableSize.width))
        let canvasH = max(1.0, Float(drawableSize.height))
        let specs = config.preset.screens
        let frames = frameStore.snapshot()

        struct PreparedSlot {
            let slotW: Float
            let slotH: Float
            let vertices: [QuadVertex]
            let texture: MTLTexture?
        }

        var prepared: [PreparedSlot] = []
        if !specs.isEmpty {
            let bbox = config.preset.boundingBox
            let bboxMinX = Float(bbox.minX)
            let bboxMinY = Float(bbox.minY)
            let totalContentW = max(1.0, Float(bbox.width))
            let totalContentH = max(1.0, Float(bbox.height))

            let scale = min(canvasW / totalContentW, canvasH / totalContentH)
            let scaledTotalW = totalContentW * scale
            let scaledTotalH = totalContentH * scale

            let originX = (canvasW - scaledTotalW) * 0.5
            let originY = (canvasH - scaledTotalH) * 0.5
            let halfGapPx: Float = specs.count > 1 ? max(0.0, config.bezelGapPixels * 0.5 * scale) : 0.0

            let fullQuad: [QuadVertex] = [
                QuadVertex(position: SIMD2(-1, 1), texCoord: SIMD2(0, 0)),
                QuadVertex(position: SIMD2(1, 1), texCoord: SIMD2(1, 0)),
                QuadVertex(position: SIMD2(-1, -1), texCoord: SIMD2(0, 1)),
                QuadVertex(position: SIMD2(1, -1), texCoord: SIMD2(1, 1))
            ]

            for (index, spec) in specs.enumerated() {
                let rawX = originX + (Float(spec.x) - bboxMinX) * scale
                let rawY = originY + (Float(spec.y) - bboxMinY) * scale
                let rawW = Float(spec.width) * scale
                let rawH = Float(spec.height) * scale

                let inset = min(halfGapPx, min(rawW, rawH) * 0.15)
                let slotX = round(rawX + inset)
                let slotY = round(rawY + inset)
                let slotRight = round(rawX + rawW - inset)
                let slotBottom = round(rawY + rawH - inset)
                let slotW = max(1.0, slotRight - slotX)
                let slotH = max(1.0, slotBottom - slotY)

                let x0 = (slotX / canvasW) * 2.0 - 1.0
                let x1 = ((slotX + slotW) / canvasW) * 2.0 - 1.0
                let yTop = 1.0 - (slotY / canvasH) * 2.0
                let yBot = 1.0 - ((slotY + slotH) / canvasH) * 2.0

                let vertices: [QuadVertex] = [
                    QuadVertex(position: SIMD2(x0, yTop), texCoord: SIMD2(0, 0)),
                    QuadVertex(position: SIMD2(x1, yTop), texCoord: SIMD2(1, 0)),
                    QuadVertex(position: SIMD2(x0, yBot), texCoord: SIMD2(0, 1)),
                    QuadVertex(position: SIMD2(x1, yBot), texCoord: SIMD2(1, 1))
                ]

                let frame = index < frames.count ? frames[index] : nil
                var displayTex: MTLTexture? = frame?.texture

                if useHighQualityScaling, let frame = frame {
                    let srcW = frame.texture.width
                    let srcH = frame.texture.height
                    let dstW = max(1, Int(slotW))
                    let dstH = max(1, Int(slotH))
                    let isOneToOne = (abs(srcW - dstW) <= 1 && abs(srcH - dstH) <= 1)

                    if !isOneToOne,
                       var entry = obtainScaleCache(slotIndex: index, srcW: srcW, srcH: srcH, dstW: dstW, dstH: dstH) {
                        // Run both horizontal & vertical Catmull-Rom passes ONLY when this screen's frame changed
                        if entry.lastFrameID != frame.frameID {
                            let hPass = MTLRenderPassDescriptor()
                            hPass.colorAttachments[0].texture = entry.horizTex
                            hPass.colorAttachments[0].loadAction = .dontCare
                            hPass.colorAttachments[0].storeAction = .store
                            if let hEnc = commandBuffer.makeRenderCommandEncoder(descriptor: hPass) {
                                var hUni = Scale1DUniforms(dstLengthPx: slotW)
                                hEnc.setRenderPipelineState(scaleHorizPipeline)
                                hEnc.setVertexBytes(fullQuad, length: MemoryLayout<QuadVertex>.stride * fullQuad.count, index: 0)
                                hEnc.setFragmentTexture(frame.texture, index: 0)
                                hEnc.setFragmentBytes(&hUni, length: MemoryLayout<Scale1DUniforms>.stride, index: 0)
                                hEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                                hEnc.endEncoding()
                            }

                            let vPass = MTLRenderPassDescriptor()
                            vPass.colorAttachments[0].texture = entry.scaledTex
                            vPass.colorAttachments[0].loadAction = .dontCare
                            vPass.colorAttachments[0].storeAction = .store
                            if let vEnc = commandBuffer.makeRenderCommandEncoder(descriptor: vPass) {
                                var vUni = Scale1DUniforms(dstLengthPx: slotH)
                                vEnc.setRenderPipelineState(scaleVertPipeline)
                                vEnc.setVertexBytes(fullQuad, length: MemoryLayout<QuadVertex>.stride * fullQuad.count, index: 0)
                                vEnc.setFragmentTexture(entry.horizTex, index: 0)
                                vEnc.setFragmentBytes(&vUni, length: MemoryLayout<Scale1DUniforms>.stride, index: 0)
                                vEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                                vEnc.endEncoding()
                            }

                            entry.lastFrameID = frame.frameID
                            scaleCache[index] = entry
                        }
                        displayTex = entry.scaledTex
                    }
                }

                prepared.append(PreparedSlot(
                    slotW: slotW,
                    slotH: slotH,
                    vertices: vertices,
                    texture: displayTex
                ))
            }
        }

        // Drop stale cache entries if preset shrank
        if scaleCache.count > specs.count {
            scaleCache = scaleCache.filter { $0.key < specs.count }
        }

        // Final composite pass: 1-tap exact copy of each cached/1:1 screen onto the output drawable
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        passDesc.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        for slot in prepared {
            if let tex = slot.texture {
                encoder.setRenderPipelineState(simpleTexturePipeline)
                encoder.setVertexBytes(slot.vertices, length: MemoryLayout<QuadVertex>.stride * slot.vertices.count, index: 0)
                encoder.setFragmentTexture(tex, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            } else {
                var uniforms = PlaceholderUniforms(
                    fillColor: SIMD4<Float>(0.08, 0.09, 0.12, 1.0),
                    borderColor: SIMD4<Float>(0.34, 0.38, 0.46, 1.0),
                    slotSizePx: SIMD2<Float>(slot.slotW, slot.slotH),
                    borderWidthPx: max(1.5, backingScale)
                )
                encoder.setRenderPipelineState(placeholderPipeline)
                encoder.setVertexBytes(slot.vertices, length: MemoryLayout<QuadVertex>.stride * slot.vertices.count, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PlaceholderUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

/// Fullscreen VSync-driven output view for the isolated physical display.
/// Runs `nextDrawable()` and Metal encoding entirely on a dedicated `.userInteractive` queue
/// driven by `CVDisplayLink` (never touches the main thread at 60Hz) and skips unchanged frames.
final class MetalCompositorView: NSView {
    private let metalLayer = CAMetalLayer()
    private let renderer: MetalCompositorRenderer?
    private let frameStore: FrameStore
    private let renderQueue = DispatchQueue(label: "local.kosei.refractdisplay.output", qos: .userInteractive)
    private let stateLock = NSLock()

    private var config: CompositorConfig
    private var targetDisplayID: CGDirectDisplayID
    private var drawableSize: CGSize = .zero
    private var backingScale: Float = 1.0
    private var isRendering = false
    private var needsRedraw = true
    private var lastRenderedVersion: UInt64 = .max
    private var displayLink: CVDisplayLink?

    init(
        frame: CGRect,
        device: MTLDevice,
        frameStore: FrameStore,
        config: CompositorConfig = CompositorConfig(),
        displayID: CGDirectDisplayID
    ) {
        self.frameStore = frameStore
        self.config = config
        self.targetDisplayID = displayID
        self.renderer = MetalCompositorRenderer(device: device, frameStore: frameStore, useHighQualityScaling: true)
        super.init(frame: frame)

        wantsLayer = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.displaySyncEnabled = true
        metalLayer.maximumDrawableCount = 3
        layer = metalLayer

        updateDrawableMetrics()
        startDisplayLink(for: displayID)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    override func layout() {
        super.layout()
        updateDrawableMetrics()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableMetrics()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableMetrics()
    }

    func updateConfig(_ config: CompositorConfig) {
        stateLock.lock()
        self.config = config
        self.needsRedraw = true
        stateLock.unlock()
    }

    func updateDisplayID(_ displayID: CGDirectDisplayID) {
        targetDisplayID = displayID
        if let link = displayLink {
            CVDisplayLinkSetCurrentCGDisplay(link, displayID)
        } else {
            startDisplayLink(for: displayID)
        }
        updateDrawableMetrics()
    }

    func stop() {
        if let link = displayLink {
            CVDisplayLinkStop(link)
            displayLink = nil
        }
    }

    private func updateDrawableMetrics() {
        let scale = window?.backingScaleFactor
            ?? DisplayDetector.screen(for: targetDisplayID)?.backingScaleFactor
            ?? 1.0
        metalLayer.contentsScale = scale
        let w = max(1, round(bounds.width * scale))
        let h = max(1, round(bounds.height * scale))
        let newSize = CGSize(width: w, height: h)
        if metalLayer.drawableSize != newSize {
            metalLayer.drawableSize = newSize
        }
        stateLock.lock()
        drawableSize = newSize
        backingScale = Float(scale)
        needsRedraw = true
        stateLock.unlock()
    }

    private func startDisplayLink(for displayID: CGDirectDisplayID) {
        stop()
        var linkOut: CVDisplayLink?
        if CVDisplayLinkCreateWithCGDisplay(displayID, &linkOut) != kCVReturnSuccess || linkOut == nil {
            CVDisplayLinkCreateWithActiveCGDisplays(&linkOut)
        }
        guard let link = linkOut else { return }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CVDisplayLinkOutputCallback = { _, _, _, _, _, context -> CVReturn in
            guard let context = context else { return kCVReturnSuccess }
            let view = Unmanaged<MetalCompositorView>.fromOpaque(context).takeUnretainedValue()
            view.displayLinkTick()
            return kCVReturnSuccess
        }
        CVDisplayLinkSetOutputCallback(link, callback, userInfo)
        CVDisplayLinkStart(link)
        self.displayLink = link
    }

    private func displayLinkTick() {
        let currentVersion = frameStore.version

        stateLock.lock()
        if isRendering {
            stateLock.unlock()
            return
        }
        if !needsRedraw && currentVersion == lastRenderedVersion {
            stateLock.unlock()
            return
        }
        let size = drawableSize
        let scale = backingScale
        let cfg = config
        guard size.width >= 1, size.height >= 1 else {
            stateLock.unlock()
            return
        }
        isRendering = true
        needsRedraw = false
        lastRenderedVersion = currentVersion
        stateLock.unlock()

        let layerRef = metalLayer
        let rendererRef = renderer
        renderQueue.async { [weak self] in
            defer {
                if let self = self {
                    self.stateLock.lock()
                    self.isRendering = false
                    self.stateLock.unlock()
                }
            }
            autoreleasepool {
                guard let drawable = layerRef.nextDrawable(),
                      let rendererRef = rendererRef else {
                    if let self = self {
                        self.stateLock.lock()
                        self.needsRedraw = true
                        self.stateLock.unlock()
                    }
                    return
                }
                rendererRef.render(
                    into: drawable,
                    drawableSize: size,
                    backingScale: scale,
                    config: cfg
                )
            }
        }
    }

    deinit {
        stop()
    }
}

/// Lightweight preview view for the control panel.
/// Renders via CAMetalLayer on a background queue so `nextDrawable()` never stalls the main thread
/// (or CGEventTap) during macOS Space swipe transitions, and skips work when on an inactive Space.
final class PreviewMetalView: NSView {
    private let metalLayer = CAMetalLayer()
    private let renderer: MetalCompositorRenderer?
    private let frameStore: FrameStore
    private let renderQueue = DispatchQueue(label: "local.kosei.refractdisplay.preview", qos: .userInteractive)
    private let renderLock = NSLock()
    private var isRendering = false

    private var config: CompositorConfig
    private var drawTimer: Timer?
    private var occlusionObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var needsStaticRedraw = true
    private var lastRenderedVersion: UInt64 = .max

    init(frame: CGRect, device: MTLDevice, frameStore: FrameStore, config: CompositorConfig) {
        self.frameStore = frameStore
        self.config = config
        self.renderer = MetalCompositorRenderer(
            device: device,
            frameStore: frameStore,
            useHighQualityScaling: false
        )
        super.init(frame: frame)

        wantsLayer = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.displaySyncEnabled = false
        metalLayer.cornerRadius = 6
        metalLayer.masksToBounds = true
        layer = metalLayer

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.needsStaticRedraw = true
            self?.scheduleRenderIfVisible()
        }

        startDrawTimer()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
        needsStaticRedraw = true
        scheduleRenderIfVisible()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        needsStaticRedraw = true
        scheduleRenderIfVisible()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        if let win = window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                self?.needsStaticRedraw = true
                self?.scheduleRenderIfVisible()
            }
        }
        updateDrawableSize()
        needsStaticRedraw = true
        scheduleRenderIfVisible()
    }

    func updateConfig(_ config: CompositorConfig) {
        self.config = config
        needsStaticRedraw = true
        scheduleRenderIfVisible()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let w = max(1, round(bounds.width * scale))
        let h = max(1, round(bounds.height * scale))
        let newSize = CGSize(width: w, height: h)
        if metalLayer.drawableSize != newSize {
            metalLayer.drawableSize = newSize
        }
    }

    private func startDrawTimer() {
        guard drawTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.scheduleRenderIfVisible()
        }
        RunLoop.main.add(timer, forMode: .default)
        drawTimer = timer
    }

    private func scheduleRenderIfVisible() {
        guard let win = window,
              win.isVisible,
              win.isOnActiveSpace,
              win.occlusionState.contains(.visible),
              !isHiddenOrHasHiddenAncestor,
              bounds.width > 1,
              bounds.height > 1 else {
            return
        }

        let currentVersion = frameStore.version
        guard needsStaticRedraw || currentVersion != lastRenderedVersion else { return }

        renderLock.lock()
        if isRendering {
            renderLock.unlock()
            return
        }
        isRendering = true
        renderLock.unlock()

        let drawableSize = metalLayer.drawableSize
        guard drawableSize.width >= 1, drawableSize.height >= 1 else {
            renderLock.lock()
            isRendering = false
            renderLock.unlock()
            return
        }

        lastRenderedVersion = currentVersion
        needsStaticRedraw = false

        let backingScale = Float(metalLayer.contentsScale)
        let currentConfig = config
        let layerRef = metalLayer
        let rendererRef = renderer

        renderQueue.async { [weak self] in
            defer {
                if let self = self {
                    self.renderLock.lock()
                    self.isRendering = false
                    self.renderLock.unlock()
                }
            }
            autoreleasepool {
                guard let drawable = layerRef.nextDrawable(),
                      let rendererRef = rendererRef else {
                    DispatchQueue.main.async { [weak self] in
                        self?.needsStaticRedraw = true
                    }
                    return
                }
                rendererRef.render(
                    into: drawable,
                    drawableSize: drawableSize,
                    backingScale: backingScale,
                    config: currentConfig
                )
            }
        }
    }

    deinit {
        drawTimer?.invalidate()
        drawTimer = nil
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }
}
