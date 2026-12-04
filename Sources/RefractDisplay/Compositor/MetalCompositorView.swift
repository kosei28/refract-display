import Foundation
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
    var onDrawableSizeChanged: (() -> Void)?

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

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        onDrawableSizeChanged?()
    }

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let passDesc = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        let canvasW = max(1.0, Float(view.drawableSize.width))
        let canvasH = max(1.0, Float(view.drawableSize.height))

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
                let backingScale = Float(view.window?.backingScaleFactor ?? 2.0)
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

final class MetalCompositorView: MTKView {
    private var renderer: MetalCompositorRenderer?
    private let frameStore: FrameStore
    private let useTimerDrivenLoop: Bool
    private var drawTimer: Timer?
    private var needsStaticRedraw: Bool = true
    private var lastHadFrames: Bool = false

    init(
        frame: CGRect,
        device: MTLDevice,
        frameStore: FrameStore,
        config: CompositorConfig = CompositorConfig(),
        useTimerDrivenLoop: Bool = false
    ) {
        self.frameStore = frameStore
        self.useTimerDrivenLoop = useTimerDrivenLoop
        super.init(frame: frame, device: device)
        self.colorPixelFormat = .bgra8Unorm
        self.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        self.preferredFramesPerSecond = 60
        self.framebufferOnly = true
        self.layer?.isOpaque = true

        if let r = MetalCompositorRenderer(device: device, frameStore: frameStore, config: config) {
            r.onDrawableSizeChanged = { [weak self] in
                self?.needsStaticRedraw = true
            }
            self.renderer = r
            self.delegate = r
        }

        if useTimerDrivenLoop {
            // Explicit manual draw mode driven by a RunLoop timer so virtual displays
            // (which lack a physical VSync CVDisplayLink) never freeze after hide/reopen.
            self.isPaused = true
            self.enableSetNeedsDisplay = false
            startDrawTimer()
        } else {
            self.isPaused = false
            self.enableSetNeedsDisplay = false
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if useTimerDrivenLoop {
            needsStaticRedraw = true
            startDrawTimer()
            if window?.isVisible == true {
                needsStaticRedraw = false
                self.draw()
            }
        }
    }

    private func startDrawTimer() {
        guard drawTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self = self,
                  let win = self.window,
                  win.isVisible,
                  !self.isHiddenOrHasHiddenAncestor,
                  self.bounds.width > 1,
                  self.bounds.height > 1 else {
                return
            }
            let hasFrames = self.frameStore.hasFrames
            if hasFrames || self.lastHadFrames || self.needsStaticRedraw {
                self.lastHadFrames = hasFrames
                self.needsStaticRedraw = false
                self.draw()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        drawTimer = timer
    }

    func updateConfig(_ config: CompositorConfig) {
        renderer?.config = config
        if useTimerDrivenLoop {
            needsStaticRedraw = true
            if window?.isVisible == true && bounds.width > 1 && bounds.height > 1 {
                needsStaticRedraw = false
                self.draw()
            }
        }
    }

    deinit {
        drawTimer?.invalidate()
        drawTimer = nil
    }
}
