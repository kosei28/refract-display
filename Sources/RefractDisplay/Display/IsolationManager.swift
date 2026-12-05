import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// Enforces cursor confinement outside the isolated output display, emergency stop hotkey (Ctrl+Opt+Cmd+Esc),
/// automatic rescue of stray windows on the isolated physical display, and optional CGDisplayCapture.
/// The CGEventTap runs on its own dedicated .userInteractive thread so main-thread AppKit/UI/Metal work
/// can never stall mouse input.
final class IsolationManager {
    private let stateLock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?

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
        stateLock.lock()
        self.allowedDisplays = allowedDisplays
        self.isolatedDisplayID = isolatedDisplayID
        self.isolationAnchorCorner = isolationAnchorCorner
        self.primaryDisplayID = primaryDisplayID
        stateLock.unlock()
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
        stateLock.lock()
        isSoftClamping = false
        lastSafePos = nil
        lastRawLoc = nil
        lastWarpedPos = nil
        lastWarpTime = 0
        skipNextRawDelta = false
        pendingSync = nil
        stateLock.unlock()
        stopWindowGuard()
        stopEventTap()
        releaseCapturedDisplay()
    }

    // MARK: - Event Tap (Dedicated .userInteractive Thread)

    private func startEventTap() -> Bool {
        stateLock.lock()
        let alreadyRunning = (eventTap != nil)
        stateLock.unlock()
        if alreadyRunning { return true }

        guard Self.hasAccessibilityPermission(prompt: false) else {
            AppLogger.log("IsolationManager: startEventTap skipped (no Accessibility permission)")
            return false
        }

        let readySem = DispatchSemaphore(value: 0)
        var started = false

        let thread = Thread { [weak self] in
            guard let self = self else {
                readySem.signal()
                return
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
                readySem.signal()
                return
            }

            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            self.stateLock.lock()
            self.eventTap = tap
            self.runLoopSource = source
            self.tapRunLoop = rl
            self.stateLock.unlock()

            started = true
            AppLogger.log("IsolationManager: eventTap started on dedicated thread (\(tapLocationName))")
            readySem.signal()

            CFRunLoopRun()

            // Clean up on the tap's own thread after CFRunLoopStop
            CFRunLoopRemoveSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        thread.name = "local.kosei.refractdisplay.eventtap"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()

        _ = readySem.wait(timeout: .now() + 1.0)
        return started
    }

    private func stopEventTap() {
        stateLock.lock()
        let tap = eventTap
        let rl = tapRunLoop
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        stateLock.unlock()

        if let tap = tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl = rl {
            CFRunLoopStop(rl)
        }
        tapThread = nil
    }

    private func warpCursorIntoPrimaryDisplay() {
        stateLock.lock()
        let pID = primaryDisplayID
        let allowed = allowedDisplays
        stateLock.unlock()

        if pID != kCGNullDirectDisplay {
            let b = CGDisplayBounds(pID)
            if b.width > 0 && b.height > 0 {
                CGDisplayMoveCursorToPoint(pID, CGPoint(x: b.width * 0.5, y: b.height * 0.5))
                return
            }
        }
        if let first = allowed.first {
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
        stateLock.lock()
        let isolatedID = isolatedDisplayID
        let primaryID = primaryDisplayID
        stateLock.unlock()

        guard Self.hasAccessibilityPermission(prompt: false),
              let isolatedID = isolatedID,
              primaryID != kCGNullDirectDisplay else { return }

        let isolatedRect = CGDisplayBounds(isolatedID)
        let primaryBounds = CGDisplayBounds(primaryID)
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
            stateLock.lock()
            let tap = eventTap
            stateLock.unlock()
            if let tap = tap {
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

        stateLock.lock()
        let isolated = isolatedDisplayID
        let allowed = allowedDisplays
        let anchorCorner = isolationAnchorCorner
        let prevSafe = lastSafePos
        let prevRawLoc = lastRawLoc
        let wasSoftClamping = isSoftClamping
        let skipDelta = skipNextRawDelta
        stateLock.unlock()

        guard isolated != nil, !allowed.isEmpty else {
            return Unmanaged.passUnretained(event)
        }

        let loc = event.location
        let isInsideAllowed = allowed.contains { entry in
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
            stateLock.lock()
            lastSafePos = loc
            lastRawLoc = loc
            isSoftClamping = false
            skipNextRawDelta = false
            stateLock.unlock()
            return Unmanaged.passUnretained(event)
        }

        var nextPos: CGPoint
        var isMovingAwayFromCorner = false

        if !wasSoftClamping {
            // First frame crossing out of allowed workspace: land cleanly on the boundary corner/edge.
            nextPos = clampPoint(loc, toNearestDisplayIn: allowed)
            if loc.x < anchorCorner.x + 2.0 && loc.y < anchorCorner.y {
                nextPos.x = max(nextPos.x, anchorCorner.x + 2.0)
                nextPos.y = max(nextPos.y, anchorCorner.y + 2.0)
            }
        } else {
            let basePos = prevSafe ?? clampPoint(loc, toNearestDisplayIn: allowed)
            nextPos = basePos

            if isMotionEvent, !skipDelta, let prevRaw = prevRawLoc {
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
                nextPos = clampPoint(candidate, toNearestDisplayIn: allowed)

                if nextPos.x <= anchorCorner.x + 1.0 && nextPos.y <= anchorCorner.y + 1.0 && (dx < 0 || dy < 0) {
                    nextPos.x = max(nextPos.x, anchorCorner.x + 2.0)
                    nextPos.y = max(nextPos.y, anchorCorner.y + 2.0)
                }

                if hypot(nextPos.x - basePos.x, nextPos.y - basePos.y) >= 0.5 && (dx > 0 || dy > 0) {
                    isMovingAwayFromCorner = true
                }
            }
        }

        stateLock.lock()
        lastSafePos = nextPos
        if isMotionEvent {
            lastRawLoc = loc
            skipNextRawDelta = false
        }
        isSoftClamping = true
        stateLock.unlock()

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
        stateLock.lock()
        let alreadyQueued = (pendingSync != nil)
        pendingSync = (point, suppressNextDelta)
        stateLock.unlock()

        if !alreadyQueued {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.stateLock.lock()
                let isActive = (self.eventTap != nil)
                let pending = self.pendingSync
                self.pendingSync = nil
                let prevWarped = self.lastWarpedPos
                let prevTime = self.lastWarpTime
                self.stateLock.unlock()

                guard isActive, let pending = pending else { return }
                let target = pending.point

                let now = CACurrentMediaTime()
                let moved = prevWarped.map { hypot(target.x - $0.x, target.y - $0.y) >= 0.5 } ?? true
                if !moved && (now - prevTime) < 0.05 {
                    return
                }

                self.stateLock.lock()
                self.lastWarpedPos = target
                self.lastWarpTime = now
                if pending.suppressNextDelta {
                    self.skipNextRawDelta = true
                }
                self.stateLock.unlock()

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
