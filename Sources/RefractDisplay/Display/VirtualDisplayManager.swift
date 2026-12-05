import Foundation
import CoreGraphics
import CGVirtualDisplayBridge

enum VirtualDisplayError: LocalizedError {
    case unsupported
    case emptyPreset
    case creationFailed(Int)
    case activationTimeout
    case configurationFailed(CGError)

    var errorDescription: String? {
        switch self {
        case .unsupported:
            return "この macOS 環境では CGVirtualDisplay が利用できません。"
        case .emptyPreset:
            return "仮想ディスプレイが 1 枚以上設定されていません。"
        case .creationFailed(let index):
            return "仮想ディスプレイ #\(index + 1) の作成に失敗しました。"
        case .activationTimeout:
            return "仮想ディスプレイの認識待機がタイムアウトしました。"
        case .configurationFailed(let err):
            return "ディスプレイ配置の設定に失敗しました（CGError: \(err.rawValue)）。"
        }
    }
}

final class VirtualDisplayManager {
    private var handles: [RDVirtualDisplayHandle] = []
    private var primaryIndex: Int = 0

    var orderedVirtualDisplayIDs: [CGDirectDisplayID] {
        handles.map(\.displayID).filter { $0 != kCGNullDirectDisplay }
    }

    var allVirtualDisplayIDs: Set<CGDirectDisplayID> {
        Set(orderedVirtualDisplayIDs)
    }

    var primaryDisplayID: CGDirectDisplayID? {
        guard !handles.isEmpty else { return nil }
        let idx = min(max(primaryIndex, 0), handles.count - 1)
        let id = handles[idx].displayID
        return id != kCGNullDirectDisplay ? id : nil
    }

    /// Returns the top-left corner of the highest (and leftmost if tied) virtual display,
    /// where the isolated target output display is parked.
    var isolationAnchorCorner: CGPoint {
        let rects = orderedVirtualDisplayIDs.map { CGDisplayBounds($0) }
        guard let anchor = rects.min(by: { a, b in
            if abs(a.minY - b.minY) > 1.0 { return a.minY < b.minY }
            return a.minX < b.minX
        }) else {
            return .zero
        }
        return CGPoint(x: anchor.minX, y: anchor.minY)
    }

    func virtualDisplayGeometries() -> [(id: CGDirectDisplayID, rect: CGRect)] {
        orderedVirtualDisplayIDs.map { ($0, CGDisplayBounds($0)) }
    }

    func createVirtualDisplays(
        preset: DisplayPreset,
        hiDPI: Bool,
        refreshRate: Double = 60.0,
        targetDisplayID: CGDirectDisplayID?
    ) async throws -> [CGDirectDisplayID] {
        guard RDVirtualDisplayHandle.isSupported() else {
            throw VirtualDisplayError.unsupported
        }
        guard !preset.screens.isEmpty else {
            throw VirtualDisplayError.emptyPreset
        }

        destroyAll()

        var created: [RDVirtualDisplayHandle] = []
        for (index, spec) in preset.screens.enumerated() {
            let name = "Refract \(index + 1)"
            guard let handle = RDVirtualDisplayHandle(
                name: name,
                logicalWidth: spec.width,
                logicalHeight: spec.height,
                refreshRate: refreshRate,
                hiDPI: hiDPI,
                productID: UInt32(0x0020 + index),
                serialNumber: UInt32(2001 + index),
                sizeInMillimeters: spec.sizeInMillimeters
            ) else {
                created.forEach { $0.invalidate() }
                throw VirtualDisplayError.creationFailed(index)
            }
            created.append(handle)
            AppLogger.log("Created virtual display #\(index + 1) id=\(handle.displayID) (\(spec.width)x\(spec.height) hiDPI=\(hiDPI))")
        }

        self.handles = created
        self.primaryIndex = preset.safePrimaryIndex
        let expectedIDs = Set(created.map(\.displayID))

        // Wait until WindowServer exposes all virtual displays online
        var ready = false
        for _ in 0..<40 {
            let online = Set(DisplayDetector.onlineDisplayIDs())
            if expectedIDs.isSubset(of: online) {
                ready = true
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard ready else {
            destroyAll()
            throw VirtualDisplayError.activationTimeout
        }

        try await Task.sleep(nanoseconds: 250_000_000)

        // Step 1: Break ONLY unintended auto-mirroring involving the newly created virtual displays.
        // Preserve any intentional physical-to-physical mirroring configured by the user in System Settings.
        if try disableVirtualMirroring(virtualIDs: expectedIDs) {
            try await Task.sleep(nanoseconds: 250_000_000)
        }

        // Step 2: Arrange virtual displays in 2D with primaryIndex at (0, 0),
        // park the single target output display at the outer top-left corner,
        // and place other active physical displays cleanly below the virtual bounding box.
        try arrangeDisplays(preset: preset, targetDisplayID: targetDisplayID)
        try await Task.sleep(nanoseconds: 250_000_000)

        return orderedVirtualDisplayIDs
    }

    /// Returns true if any online display is currently mirrored to/from one of our virtual displays
    /// (e.g. macOS auto-mirroring triggered when closing the MacBook lid into clamshell mode).
    func hasUnwantedVirtualMirroring() -> Bool {
        let virtualIDs = allVirtualDisplayIDs
        guard !virtualIDs.isEmpty else { return false }
        return DisplayDetector.onlineDisplayIDs().contains { id in
            let master = CGDisplayMirrorsDisplay(id)
            guard master != kCGNullDirectDisplay else { return false }
            return virtualIDs.contains(id) || virtualIDs.contains(master)
        }
    }

    @discardableResult
    func disableVirtualMirroring() throws -> Bool {
        try disableVirtualMirroring(virtualIDs: allVirtualDisplayIDs)
    }

    private func disableVirtualMirroring(virtualIDs: Set<CGDirectDisplayID>) throws -> Bool {
        let onlineIDs = DisplayDetector.onlineDisplayIDs()
        let unwantedMirrors = onlineIDs.filter { id in
            let master = CGDisplayMirrorsDisplay(id)
            guard master != kCGNullDirectDisplay else { return false }
            return virtualIDs.contains(id) || virtualIDs.contains(master)
        }
        guard !unwantedMirrors.isEmpty else {
            return false
        }

        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let config = configRef else {
            throw VirtualDisplayError.configurationFailed(beginErr)
        }
        for id in unwantedMirrors {
            let err = CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
            if err != .success {
                AppLogger.log("CGConfigureDisplayMirrorOfDisplay(id=\(id)) returned \(err.rawValue)")
            }
        }
        let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
        if completeErr != .success {
            CGCancelDisplayConfiguration(config)
            AppLogger.log("disableVirtualMirroring complete failed: \(completeErr.rawValue)")
            return false
        }
        return true
    }

    /// Arranges N virtual displays according to their 2D (x, y) layout with primaryIndex at (0, 0):
    /// - The single target output display is parked outside the top-left corner of the topmost-leftmost
    ///   virtual screen (guaranteed collision-free for any 2D layout: row, column, 2x2 grid, T/L shape).
    /// - Any other independent physical displays are arranged cleanly below the 2D bounding box.
    func arrangeDisplays(preset: DisplayPreset, targetDisplayID: CGDirectDisplayID?) throws {
        let ids = orderedVirtualDisplayIDs
        guard !ids.isEmpty else { return }

        var normalized = preset
        normalized.repairConnectivity()
        let pIdx = min(max(normalized.safePrimaryIndex, 0), ids.count - 1)
        self.primaryIndex = pIdx

        let virtualSet = Set(ids)
        let activePhysicalIDs = DisplayDetector.activeDisplayIDs().filter { !virtualSet.contains($0) }
        let usablePhysical = activePhysicalIDs.filter { $0 != targetDisplayID }

        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let config = configRef else {
            throw VirtualDisplayError.configurationFailed(beginErr)
        }

        // Place each virtual display at its 2D normalized coordinates (primary is at (0, 0))
        var placedScreens: [(x: Int32, y: Int32, w: Int32, h: Int32)] = []
        for (i, id) in ids.enumerated() where i < normalized.screens.count {
            let s = normalized.screens[i]
            let sx = Int32(s.x)
            let sy = Int32(s.y)
            let sw = max(Int32(s.width), 1)
            let sh = max(Int32(s.height), 1)
            CGConfigureDisplayOrigin(config, id, sx, sy)
            placedScreens.append((sx, sy, sw, sh))
        }

        // Find the topmost (and leftmost if tied) virtual screen so y < anchor.y is strictly empty
        let anchor = placedScreens.min { a, b in
            if a.y != b.y { return a.y < b.y }
            return a.x < b.x
        } ?? (0, 0, 1920, 1080)

        // Park the target output display outside the top-left corner of `anchor`
        if let targetID = targetDisplayID, activePhysicalIDs.contains(targetID) {
            let pb = CGDisplayBounds(targetID)
            let pw = max(Int32(round(pb.width)), 1)
            let ph = max(Int32(round(pb.height)), 1)
            let originX = (anchor.x + 2) - pw
            let originY = anchor.y - ph
            CGConfigureDisplayOrigin(config, targetID, originX, originY)
            AppLogger.log("Arranging TARGET display id=\(targetID) at (\(originX), \(originY)) size=(\(pw)x\(ph)) anchored to (\(anchor.x), \(anchor.y))")
        }

        // Place other independent physical displays centered below the entire 2D virtual bounding box
        if !usablePhysical.isEmpty {
            let minX = placedScreens.map(\.x).min() ?? 0
            let maxX = placedScreens.map { $0.x + $0.w }.max() ?? 1920
            let maxY = placedScreens.map { $0.y + $0.h }.max() ?? 1080
            let totalUsableW = usablePhysical.reduce(Int32(0)) { acc, id in
                acc + max(Int32(round(CGDisplayBounds(id).width)), 1)
            }
            var curX = minX + ((maxX - minX) - totalUsableW) / 2
            for physID in usablePhysical {
                let pb = CGDisplayBounds(physID)
                let pw = max(Int32(round(pb.width)), 1)
                let ph = max(Int32(round(pb.height)), 1)
                CGConfigureDisplayOrigin(config, physID, curX, maxY)
                AppLogger.log("Arranging USABLE physical display id=\(physID) at (\(curX), \(maxY)) size=(\(pw)x\(ph))")
                curX += pw
            }
        }

        let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
        if completeErr != .success {
            CGCancelDisplayConfiguration(config)
            throw VirtualDisplayError.configurationFailed(completeErr)
        }
    }

    func destroyAll() {
        for handle in handles {
            handle.invalidate()
        }
        handles.removeAll()
        primaryIndex = 0
    }

    deinit {
        destroyAll()
    }
}
