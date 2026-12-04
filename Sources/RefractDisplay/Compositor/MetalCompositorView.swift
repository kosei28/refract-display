import Foundation
import AppKit
import QuartzCore
import Metal
import MetalKit
import simd

struct CompositorConfig {
    var preset: DisplayPreset = DisplayPreset.builtInPresets[0]
    var bezelGapPixels: Float = 10.0
}

private struct QuadVertex {
    var position: SIMD2<Float>
    var texCoord: SIMD2<Float>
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

fragment float4 quad_fragment(VertexOut in [[stage_in]],
                              texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    return tex.sample(s, in.texCoord);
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

final class MetalCompositorRenderer: NSObject, MTKViewDelegate {
    private let commandQueue: MTLCommandQueue
    private let texturePipeline: MTLRenderPipelineState
    private let placeholderPipeline: MTLRenderPipelineState
    private let frameStore: FrameStore

    var config: CompositorConfig

    init?(device: MTLDevice, frameStore: FrameStore, config: CompositorConfig = CompositorConfig()) {
        guard let queue = device.makeCommandQueue() else { return nil }
        self.commandQueue = queue
        self.frameStore = frameStore
        self.config = config

        do {
            let library = try device.makeLibrary(source: kMetalShaderSource, options: nil)
            guard let vFunc = library.makeFunction(name: "quad_vertex"),
                  let fFunc = library.makeFunction(name: "quad_fragment"),
                  let pFunc = library.makeFunction(name: "placeholder_fragment") else {
                return nil
            }

            let texDesc = MTLRenderPipelineDescriptor()
            texDesc.vertexFunction = vFunc
            texDesc.fragmentFunction = fFunc
            texDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.texturePipeline = try device.makeRenderPipelineState(descriptor: texDesc)

            let phDesc = MTLRenderPipelineDescriptor()
            phDesc.vertexFunction = vFunc
            phDesc.fragmentFunction = pFunc
            phDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.placeholderPipeline = try device.makeRenderPipelineState(descriptor: phDesc)
        } catch {
            AppLogger.log("Metal pipeline error: \(error.localizedDescription)")
            return nil
        }

        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable else { return }
        let backingScale = Float(view.window?.backingScaleFactor ?? 2.0)
        render(into: drawable, drawableSize: view.drawableSize, backingScale: backingScale, config: config)
    }

    func render(
        into drawable: CAMetalDrawable,
        drawableSize: CGSize,
        backingScale: Float,
        config: CompositorConfig
    ) {
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        passDesc.colorAttachments[0].storeAction = .store

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        let canvasW = max(1.0, Float(drawableSize.width))
        let canvasH = max(1.0, Float(drawableSize.height))

        let specs = config.preset.screens
        guard !specs.isEmpty else {
            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return
        }

        // Aspect-fit the full 2D bounding box of all virtual screens into any target display aspect ratio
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

        // Uniform 2D bezel gap (half-inset on each screen edge so adjacent horizontal/vertical gaps equal `gap`)
        let halfGapPx: Float = specs.count > 1 ? max(0.0, config.bezelGapPixels * 0.5 * scale) : 0.0

        let frames = frameStore.snapshot()

        for (index, spec) in specs.enumerated() {
            let rawX = originX + (Float(spec.x) - bboxMinX) * scale
            let rawY = originY + (Float(spec.y) - bboxMinY) * scale
            let rawW = Float(spec.width) * scale
            let rawH = Float(spec.height) * scale

            let inset = min(halfGapPx, min(rawW, rawH) * 0.15)
            let slotX = rawX + inset
            let slotY = rawY + inset
            let slotW = max(1.0, rawW - inset * 2.0)
            let slotH = max(1.0, rawH - inset * 2.0)

            // Convert pixel coordinates (top-left origin) to Metal NDC (-1..1, +Y up)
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
            if let frame = frame {
                encoder.setRenderPipelineState(texturePipeline)
                encoder.setVertexBytes(vertices, length: MemoryLayout<QuadVertex>.stride * vertices.count, index: 0)
                encoder.setFragmentTexture(frame.texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            } else {
                var uniforms = PlaceholderUniforms(
                    fillColor: SIMD4<Float>(0.08, 0.09, 0.12, 1.0),
                    borderColor: SIMD4<Float>(0.34, 0.38, 0.46, 1.0),
                    slotSizePx: SIMD2<Float>(slotW, slotH),
                    borderWidthPx: max(1.5, backingScale)
                )
                encoder.setRenderPipelineState(placeholderPipeline)
                encoder.setVertexBytes(vertices, length: MemoryLayout<QuadVertex>.stride * vertices.count, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PlaceholderUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

/// Fullscreen 60fps CVDisplayLink-driven output view for the isolated physical display.
final class MetalCompositorView: MTKView {
    private var renderer: MetalCompositorRenderer?

    init(
        frame: CGRect,
        device: MTLDevice,
        frameStore: FrameStore,
        config: CompositorConfig = CompositorConfig()
    ) {
        super.init(frame: frame, device: device)
        self.colorPixelFormat = .bgra8Unorm
        self.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        self.preferredFramesPerSecond = 60
        self.framebufferOnly = true
        self.layer?.isOpaque = true
        self.isPaused = false
        self.enableSetNeedsDisplay = false

        if let r = MetalCompositorRenderer(device: device, frameStore: frameStore, config: config) {
            self.renderer = r
            self.delegate = r
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateConfig(_ config: CompositorConfig) {
        renderer?.config = config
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
    private var lastHadFrames = false

    init(frame: CGRect, device: MTLDevice, frameStore: FrameStore, config: CompositorConfig) {
        self.frameStore = frameStore
        self.config = config
        self.renderer = MetalCompositorRenderer(device: device, frameStore: frameStore, config: config)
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

        let hasFrames = frameStore.hasFrames
        guard hasFrames || lastHadFrames || needsStaticRedraw else { return }

        renderLock.lock()
        if isRendering {
            renderLock.unlock()
            return
        }
        isRendering = true
        renderLock.unlock()

        lastHadFrames = hasFrames
        needsStaticRedraw = false

        let drawableSize = metalLayer.drawableSize
        guard drawableSize.width >= 1, drawableSize.height >= 1 else {
            renderLock.lock()
            isRendering = false
            renderLock.unlock()
            return
        }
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
