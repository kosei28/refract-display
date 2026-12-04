import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// Enforces cursor confinement outside the isolated output display, emergency stop hotkey (Ctrl+Opt+Cmd+Esc),
/// automatic rescue of stray windows on the isolated physical display, and optional CGDisplayCapture.
/// All methods and callbacks execute on the main thread (CGEventTap runs on CFRunLoopGetMain).
final class IsolationManager {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var windowWatchTimer: Timer?
    private var workspaceObserver: NSObjectProtocol?
    private let windowGuardQueue = DispatchQueue(label: "local.kosei.refractdisplay.windowguard", qos: .utility)
    private let windowGuardLock = NSLock()
    private var isRescuingWindows = false

    private var allowedDisplays: [(id: CGDirectDisplayID, rect: CGRect)] = []
    private var isolatedDisplayID: CGDirectDisplayID?
    private var isolationAnchorCorner: CGPoint = .zero
    private var primaryDisplayID: CGDirectDisplayID = kCGNullDirectDisplay
    private var capturedDisplayID: CGDirectDisplayID?

    // Soft-clamping state: prevents corner sticking when WindowServer's raw event.location
    // drifts deep into the isolated display while pushing against the top-left corner.
    private var lastSafePos: CGPoint?
    private var lastRawLoc: CGPoint?
    private var lastWarpedPos: CGPoint?
    private var lastWarpTime: CFTimeInterval = 0
    private var isSoftClamping: Bool = false
    private var skipNextRawDelta: Bool = false
    private var pendingSync: (point: CGPoint, suppressNextDelta: Bool)?

    var onEmergencyEscape: (() -> Void)?

    var isDisplayCaptured: Bool {
        capturedDisplayID != nil
    }

    static func hasAccessibilityPermission(prompt: Bool = false) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func updateGeometry(
        allowedDisplays: [(id: CGDirectDisplayID, rect: CGRect)],
        isolatedDisplayID: CGDirectDisplayID?,
        isolationAnchorCorner: CGPoint,
        primaryDisplayID: CGDirectDisplayID
    ) {
        self.allowedDisplays = allowedDisplays
        self.isolatedDisplayID = isolatedDisplayID
        self.isolationAnchorCorner = isolationAnchorCorner
        self.primaryDisplayID = primaryDisplayID
    }

    func start(warpToPrimary: Bool = true) {
        _ = startEventTap()
        startWindowGuard()
        rescueStrayWindows()
        if warpToPrimary {
            warpCursorIntoPrimaryDisplay()
        }
    }

    func stopAll() {
        isSoftClamping = false
        lastSafePos = nil
        lastRawLoc = nil
        lastWarpedPos = nil
        lastWarpTime = 0
        skipNextRawDelta = false
        pendingSync = nil
        stopWindowGuard()
        stopEventTap()
        releaseCapturedDisplay()
    }

    // MARK: - Event Tap

    private func startEventTap() -> Bool {
        if eventTap != nil { return true }
        guard Self.hasAccessibilityPermission(prompt: false) else {
            AppLogger.log("IsolationManager: startEventTap skipped (no Accessibility permission)")
            return false
        }

        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue) |
            (1 << CGEventType.otherMouseDragged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.rightMouseUp.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { proxy, type, event, refcon -> Unmanaged<CGEvent>? in
            guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
            let manager = Unmanaged<IsolationManager>.fromOpaque(refcon).takeUnretainedValue()
            return manager.handleEvent(proxy: proxy, type: type, event: event)
        }

        // Prefer .cghidEventTap (lowest HID layer before WindowServer), fallback to .cgSessionEventTap
        var tapLocationName = "cghidEventTap"
        var createdTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        )
        if createdTap == nil {
            tapLocationName = "cgSessionEventTap"
            createdTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: userInfo
            )
        }
        guard let tap = createdTap else {
            AppLogger.log("IsolationManager: CGEvent.tapCreate failed")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        AppLogger.log("IsolationManager: eventTap started (\(tapLocationName))")
        return true
    }

    private func stopEventTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    private func warpCursorIntoPrimaryDisplay() {
        if primaryDisplayID != kCGNullDirectDisplay {
            let b = CGDisplayBounds(primaryDisplayID)
            if b.width > 0 && b.height > 0 {
                CGDisplayMoveCursorToPoint(primaryDisplayID, CGPoint(x: b.width * 0.5, y: b.height * 0.5))
                return
            }
        }
        if let first = allowedDisplays.first {
            CGDisplayMoveCursorToPoint(first.id, CGPoint(x: first.rect.width * 0.5, y: first.rect.height * 0.5))
        }
    }

    // MARK: - Window Rescue (prevents stray windows on the isolated output display)

    private func startWindowGuard() {
        stopWindowGuard()
        windowWatchTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.rescueStrayWindows()
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self?.rescueStrayWindows()
            }
        }
    }

    private func stopWindowGuard() {
        windowWatchTimer?.invalidate()
        windowWatchTimer = nil
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
    }

    private func rescueStrayWindows() {
        guard Self.hasAccessibilityPermission(prompt: false),
              let isolatedID = isolatedDisplayID,
              primaryDisplayID != kCGNullDirectDisplay else { return }

        let isolatedRect = CGDisplayBounds(isolatedID)
        let primaryBounds = CGDisplayBounds(primaryDisplayID)
        guard isolatedRect.width > 0, isolatedRect.height > 0,
              primaryBounds.width > 0, primaryBounds.height > 0 else { return }

        windowGuardLock.lock()
        if isRescuingWindows {
            windowGuardLock.unlock()
            return
        }
        isRescuingWindows = true
        windowGuardLock.unlock()

        let selfPID = ProcessInfo.processInfo.processIdentifier
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != selfPID && !$0.isTerminated }
            .map(\.processIdentifier)

        windowGuardQueue.async { [weak self] in
            defer {
                if let self = self {
                    self.windowGuardLock.lock()
                    self.isRescuingWindows = false
                    self.windowGuardLock.unlock()
                }
            }
            guard let self = self else { return }

            for pid in pids {
                let axApp = AXUIElementCreateApplication(pid)
                var value: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value)
                guard err == .success, let windows = value as? [AXUIElement] else { continue }

                for win in windows {
                    guard let pos = self.getAXPoint(win, attribute: kAXPositionAttribute as CFString),
                          let size = self.getAXSize(win, attribute: kAXSizeAttribute as CFString),
                          size.width > 20, size.height > 20 else { continue }

                    let winCenter = CGPoint(x: pos.x + size.width * 0.5, y: pos.y + size.height * 0.5)
                    if isolatedRect.contains(winCenter) {
                        let targetW = min(size.width, primaryBounds.width - 40)
                        let targetH = min(size.height, primaryBounds.height - 60)
                        var newOrigin = CGPoint(
                            x: primaryBounds.minX + max(20, (primaryBounds.width - targetW) * 0.5),
                            y: primaryBounds.minY + max(40, (primaryBounds.height - targetH) * 0.5)
                        )
                        if let axPos = AXValueCreate(.cgPoint, &newOrigin) {
                            AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, axPos)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Optional Exclusive Display Capture

    func captureDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        if capturedDisplayID == displayID {
            return true
        }
        releaseCapturedDisplay()
        if CGDisplayCapture(displayID) == .success {
            capturedDisplayID = displayID
            return true
        }
        return false
    }

    func releaseCapturedDisplay() {
        if let id = capturedDisplayID {
            capturedDisplayID = nil
            CGDisplayRelease(id)
        }
    }

    // MARK: - Event Tap Handler

    private func handleEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Global emergency stop hotkey: Ctrl + Option + Cmd + Escape (kVK_Escape = 53)
        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
            if keyCode == 53 && flags == [.maskControl, .maskAlternate, .maskCommand] {
                DispatchQueue.main.async { [weak self] in
                    self?.onEmergencyEscape?()
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        guard isolatedDisplayID != nil, !allowedDisplays.isEmpty else {
            return Unmanaged.passUnretained(event)
        }

        let loc = event.location
        let isInsideAllowed = allowedDisplays.contains { entry in
            let rect = entry.rect
            return loc.x >= rect.minX && loc.x <= rect.maxX &&
                   loc.y >= rect.minY && loc.y <= rect.maxY
        }

        let isMotionEvent = (
            type == .mouseMoved ||
            type == .leftMouseDragged ||
            type == .rightMouseDragged ||
            type == .otherMouseDragged
        )

        if isInsideAllowed {
            lastSafePos = loc
            lastRawLoc = loc
            isSoftClamping = false
            skipNextRawDelta = false
            return Unmanaged.passUnretained(event)
        }

        let anchorCorner = isolationAnchorCorner
        var nextPos: CGPoint
        var isMovingAwayFromCorner = false

        if !isSoftClamping {
            // First frame crossing out of allowed workspace: land cleanly on the boundary corner/edge.
            nextPos = clampPoint(loc, toNearestDisplayIn: allowedDisplays)
            if loc.x < anchorCorner.x + 2.0 && loc.y < anchorCorner.y {
                nextPos.x = max(nextPos.x, anchorCorner.x + 2.0)
                nextPos.y = max(nextPos.y, anchorCorner.y + 2.0)
            }
        } else {
            let basePos = lastSafePos ?? clampPoint(loc, toNearestDisplayIn: allowedDisplays)
            nextPos = basePos

            if isMotionEvent, !skipNextRawDelta, let prevRaw = lastRawLoc {
                let rawDX = loc.x - prevRaw.x
                let rawDY = loc.y - prevRaw.y
                let hwDX = CGFloat(event.getDoubleValueField(.mouseEventDeltaX))
                let hwDY = CGFloat(event.getDoubleValueField(.mouseEventDeltaY))

                var dx: CGFloat = 0
                var dy: CGFloat = 0
                // Reject huge warp-pullback jumps (>= 200px) while passing 100% of real user deltas
                if rawDX * hwDX > 0 && abs(rawDX) < 200 && abs(hwDX) < 200 {
                    let mag = min(abs(rawDX), abs(hwDX))
                    dx = rawDX > 0 ? mag : -mag
                }
                if rawDY * hwDY > 0 && abs(rawDY) < 200 && abs(hwDY) < 200 {
                    let mag = min(abs(rawDY), abs(hwDY))
                    dy = rawDY > 0 ? mag : -mag
                }

                let candidate = CGPoint(x: basePos.x + dx, y: basePos.y + dy)
                nextPos = clampPoint(candidate, toNearestDisplayIn: allowedDisplays)

                if nextPos.x <= anchorCorner.x + 1.0 && nextPos.y <= anchorCorner.y + 1.0 && (dx < 0 || dy < 0) {
                    nextPos.x = max(nextPos.x, anchorCorner.x + 2.0)
                    nextPos.y = max(nextPos.y, anchorCorner.y + 2.0)
                }

                if hypot(nextPos.x - basePos.x, nextPos.y - basePos.y) >= 0.5 && (dx > 0 || dy > 0) {
                    isMovingAwayFromCorner = true
                }
            }
        }

        lastSafePos = nextPos
        if isMotionEvent {
            lastRawLoc = loc
            skipNextRawDelta = false
        }
        isSoftClamping = true

        if isMotionEvent {
            // Suppress post-warp micro-rebound only when pinning at the corner;
            // never skip frames while actively moving back into the workspace (zero stickiness).
            scheduleSoftSync(to: nextPos, suppressNextDelta: !isMovingAwayFromCorner)
            return nil
        }

        event.location = nextPos
        return Unmanaged.passUnretained(event)
    }

    private func scheduleSoftSync(to point: CGPoint, suppressNextDelta: Bool) {
        let alreadyQueued = (pendingSync != nil)
        pendingSync = (point, suppressNextDelta)

        if !alreadyQueued {
            DispatchQueue.main.async { [weak self] in
                guard let self = self,
                      self.eventTap != nil,
                      let pending = self.pendingSync else { return }
                self.pendingSync = nil
                let target = pending.point

                let now = CACurrentMediaTime()
                let moved = self.lastWarpedPos.map { hypot(target.x - $0.x, target.y - $0.y) >= 0.5 } ?? true
                if !moved && (now - self.lastWarpTime) < 0.05 {
                    return
                }

                self.lastWarpedPos = target
                self.lastWarpTime = now
                if pending.suppressNextDelta {
                    self.skipNextRawDelta = true
                }

                // Move hardware cursor directly without posting synthetic events,
                // and reset macOS's post-warp local event suppression interval.
                _ = CGWarpMouseCursorPosition(target)
                CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            }
        }
    }

    private func clampPoint(
        _ point: CGPoint,
        toNearestDisplayIn displays: [(id: CGDirectDisplayID, rect: CGRect)]
    ) -> CGPoint {
        var bestPoint = point
        var bestDistSq = CGFloat.greatestFiniteMagnitude

        for entry in displays {
            let rect = entry.rect
            let minX = rect.minX
            let maxX = max(rect.minX, rect.maxX - 1.0)
            let minY = rect.minY
            let maxY = max(rect.minY, rect.maxY - 1.0)

            let cx = min(max(point.x, minX), maxX)
            let cy = min(max(point.y, minY), maxY)
            let dx = point.x - cx
            let dy = point.y - cy
            let dSq = dx * dx + dy * dy
            if dSq < bestDistSq {
                bestDistSq = dSq
                bestPoint = CGPoint(x: cx, y: cy)
            }
        }
        return bestPoint
    }

    private func getAXPoint(_ element: AXUIElement, attribute: CFString) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let axVal = value,
              CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(axVal as! AXValue, .cgPoint, &point) ? point : nil
    }

    private func getAXSize(_ element: AXUIElement, attribute: CFString) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let axVal = value,
              CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(axVal as! AXValue, .cgSize, &size) ? size : nil
    }

    deinit {
        stopAll()
    }
}
