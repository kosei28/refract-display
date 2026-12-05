import Foundation
import CoreGraphics
import CoreVideo
import CoreMedia
import Metal
import ScreenCaptureKit

struct CapturedFrame {
    /// Kept alive so the underlying IOSurface-backed MTLTexture remains valid.
    let cvTexture: CVMetalTexture
    let texture: MTLTexture
    let frameID: UInt64
}

final class FrameStore {
    private var textureCache: CVMetalTextureCache?
    private let lock = NSLock()
    private var frames: [CapturedFrame?] = []
    private var _hasFrames: Bool = false
    private var nextFrameID: UInt64 = 1
    private var _version: UInt64 = 0
    private var flushCounter: Int = 0

    var hasFrames: Bool {
        lock.lock()
        let result = _hasFrames
        lock.unlock()
        return result
    }

    var version: UInt64 {
        lock.lock()
        let v = _version
        lock.unlock()
        return v
    }

    init(device: MTLDevice) {
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache
    }

    func reset(slotCount: Int) {
        lock.lock()
        frames = Array(repeating: nil, count: max(0, slotCount))
        _hasFrames = false
        _version &+= 1
        lock.unlock()
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    func update(slotIndex: Int, pixelBuffer: CVPixelBuffer) {
        guard let cache = textureCache else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        var cvTexOut: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTexOut
        )
        guard status == kCVReturnSuccess,
              let cvTex = cvTexOut,
              let mtlTex = CVMetalTextureGetTexture(cvTex) else {
            return
        }

        var shouldFlush = false
        lock.lock()
        if slotIndex >= 0 && slotIndex < frames.count {
            let fid = nextFrameID
            nextFrameID &+= 1
            frames[slotIndex] = CapturedFrame(
                cvTexture: cvTex,
                texture: mtlTex,
                frameID: fid
            )
            _hasFrames = true
            _version &+= 1
        }
        flushCounter += 1
        if flushCounter >= 60 {
            flushCounter = 0
            shouldFlush = true
        }
        lock.unlock()

        // Periodically flush CVMetalTextureCache on the capture queue so stale IOSurface
        // wrappers do not accumulate and trigger intermittent eviction stalls.
        if shouldFlush {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    func snapshot() -> [CapturedFrame?] {
        lock.lock()
        let copy = frames
        lock.unlock()
        return copy
    }

    func clear() {
        reset(slotCount: 0)
    }
}

private final class SlotStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let slotIndex: Int
    let frameStore: FrameStore
    let onError: (Int, Error) -> Void

    init(slotIndex: Int, frameStore: FrameStore, onError: @escaping (Int, Error) -> Void) {
        self.slotIndex = slotIndex
        self.frameStore = frameStore
        self.onError = onError
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }

        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[String: Any]],
           let first = attachmentsArray.first,
           let statusRaw = first[SCStreamFrameInfo.status.rawValue] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw) {
            guard status == .complete || status == .started else {
                return
            }
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frameStore.update(slotIndex: slotIndex, pixelBuffer: pixelBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        AppLogger.log("SCStream stopped with error on screen #\(slotIndex + 1): \(error.localizedDescription)")
        onError(slotIndex, error)
    }
}

enum CaptureManagerError: LocalizedError {
    case permissionDenied
    case missingVirtualDisplays([Int])

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "「画面収録」の権限が必要です。システム設定 → プライバシーとセキュリティ → 画面収録とシステムオーディオ録音 で許可し、アプリを再起動してください。"
        case .missingVirtualDisplays(let indices):
            let names = indices.map { "#\($0 + 1)" }.joined(separator: ", ")
            return "ScreenCaptureKit で仮想ディスプレイ（\(names)）を検出できませんでした。"
        }
    }
}

final class ScreenCaptureManager {
    private let frameStore: FrameStore
    private var streams: [SCStream] = []
    private var outputs: [SlotStreamOutput] = []
    private let sampleQueue = DispatchQueue(label: "local.kosei.refractdisplay.capture", qos: .userInteractive)

    var onStreamError: ((Int, Error) -> Void)?

    init(frameStore: FrameStore) {
        self.frameStore = frameStore
    }

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    func startCapturing(
        displayIDs: [CGDirectDisplayID],
        preset: DisplayPreset,
        hiDPI: Bool,
        fps: Int = 60
    ) async throws {
        await stopCapturing()
        frameStore.reset(slotCount: displayIDs.count)

        var foundDisplays: [Int: SCDisplay] = [:]
        var lastError: Error?
        for attempt in 0..<12 {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let byID = Dictionary(uniqueKeysWithValues: content.displays.map { ($0.displayID, $0) })
                foundDisplays.removeAll()
                for (idx, targetID) in displayIDs.enumerated() {
                    if let scDisp = byID[targetID] {
                        foundDisplays[idx] = scDisp
                    }
                }
                AppLogger.log("SCShareableContent attempt \(attempt + 1): total=\(content.displays.count), matched=\(foundDisplays.count)/\(displayIDs.count)")
                if foundDisplays.count == displayIDs.count {
                    break
                }
            } catch {
                lastError = error
                AppLogger.log("SCShareableContent attempt \(attempt + 1) failed: \(error.localizedDescription)")
                if attempt == 11 {
                    throw CaptureManagerError.permissionDenied
                }
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        let missing = (0..<displayIDs.count).filter { foundDisplays[$0] == nil }
        guard missing.isEmpty else {
            if let lastError {
                AppLogger.log("Capture failed with lastError: \(lastError.localizedDescription)")
            }
            throw CaptureManagerError.missingVirtualDisplays(missing)
        }

        let scale = hiDPI ? 2 : 1
        for idx in 0..<displayIDs.count {
            guard let scDisplay = foundDisplays[idx], idx < preset.screens.count else { continue }
            let spec = preset.screens[idx]

            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int(spec.width) * scale
            config.height = Int(spec.height) * scale
            config.captureResolution = hiDPI ? .best : .nominal
            // Use 2x target fps ceiling so 60Hz VSync delivery jitter never causes SCStream to drop frames
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(30, fps * 2)))
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = true
            config.queueDepth = 3
            config.scalesToFit = true

            let output = SlotStreamOutput(slotIndex: idx, frameStore: frameStore) { [weak self] i, err in
                self?.onStreamError?(i, err)
            }
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()

            streams.append(stream)
            outputs.append(output)
            AppLogger.log("Started SCStream for screen #\(idx + 1) (displayID=\(scDisplay.displayID), \(config.width)x\(config.height))")
        }
    }

    func stopCapturing() async {
        let current = streams
        streams.removeAll()
        outputs.removeAll()

        for stream in current {
            try? await stream.stopCapture()
        }
        frameStore.clear()
    }
}
