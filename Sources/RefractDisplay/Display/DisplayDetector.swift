import Foundation
import AppKit
import CoreGraphics

struct PhysicalDisplayInfo: Identifiable, Equatable {
    let displayID: CGDirectDisplayID
    let name: String
    let width: Int
    let height: Int
    let isBuiltin: Bool

    var id: CGDirectDisplayID { displayID }

    var summary: String {
        let tag = isBuiltin ? " [内蔵]" : ""
        return "\(name)\(tag) (\(width)×\(height))"
    }
}

final class DisplayDetector {
    static func activeDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var ids = Array(repeating: CGDirectDisplayID(0), count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
            return []
        }
        return Array(ids.prefix(Int(count)))
    }

    static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var ids = Array(repeating: CGDirectDisplayID(0), count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return []
        }
        return Array(ids.prefix(Int(count)))
    }

    static func physicalDisplays(excluding excludedIDs: Set<CGDirectDisplayID>) -> [PhysicalDisplayInfo] {
        let screensByID: [CGDirectDisplayID: NSScreen] = Dictionary(
            uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
                guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                return (CGDirectDisplayID(num.uint32Value), screen)
            }
        )

        return activeDisplayIDs()
            .filter { !excludedIDs.contains($0) }
            .map { id in
                let bounds = CGDisplayBounds(id)
                let mode = CGDisplayCopyDisplayMode(id)
                let pxW = mode?.pixelWidth ?? Int(bounds.width)
                let pxH = mode?.pixelHeight ?? Int(bounds.height)
                let name = screensByID[id]?.localizedName ?? "Display \(id)"
                let builtin = CGDisplayIsBuiltin(id) != 0
                return PhysicalDisplayInfo(
                    displayID: id,
                    name: name,
                    width: pxW,
                    height: pxH,
                    isBuiltin: builtin
                )
            }
    }

    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDirectDisplayID(num.uint32Value) == displayID
        }
    }

    /// Converts a CoreGraphics global rect (top-left origin) to AppKit screen coordinates (bottom-left origin).
    static func appKitRect(fromCGRect cgRect: CGRect) -> CGRect {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(
            x: cgRect.origin.x,
            y: mainHeight - (cgRect.origin.y + cgRect.size.height),
            width: cgRect.size.width,
            height: cgRect.size.height
        )
    }
}
