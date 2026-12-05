import Foundation
import AppKit
import CoreGraphics
import Metal

/// Borderless, non-activating output window that never steals focus, never accepts mouse events,
/// and never lets AppKit clamp/constrain its frame onto another display.
final class PassiveOutputWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }
}

final class OutputWindowController {
    private let device: MTLDevice
    private let frameStore: FrameStore
    private var window: PassiveOutputWindow?
    private var metalView: MetalCompositorView?
    private var targetDisplayID: CGDirectDisplayID?

    init(device: MTLDevice, frameStore: FrameStore) {
        self.device = device
        self.frameStore = frameStore
    }

    private func resolveAppKitFrame(for displayID: CGDirectDisplayID) -> (frame: NSRect, screen: NSScreen?)? {
        guard CGDisplayIsActive(displayID) != 0 else { return nil }
        if let targetScreen = DisplayDetector.screen(for: displayID) {
            let f = targetScreen.frame
            if f.width > 0 && f.height > 0 {
                return (f, targetScreen)
            }
        }
        let cgBounds = CGDisplayBounds(displayID)
        guard cgBounds.width > 0, cgBounds.height > 0 else { return nil }
        return (DisplayDetector.appKitRect(fromCGRect: cgBounds), nil)
    }

    func show(
        on displayID: CGDirectDisplayID,
        config: CompositorConfig,
        shieldingLevel: Bool
    ) {
        guard let resolved = resolveAppKitFrame(for: displayID) else {
            AppLogger.log("OutputWindow: cannot resolve frame for displayID=\(displayID)")
            return
        }

        let targetFrame = resolved.frame
        let level: NSWindow.Level = shieldingLevel
            ? NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            : .screenSaver

        if let existing = window, let view = metalView {
            targetDisplayID = displayID
            existing.level = level
            existing.setFrame(targetFrame, display: true)
            view.frame = NSRect(origin: .zero, size: targetFrame.size)
            view.updateDisplayID(displayID)
            view.updateConfig(config)
            existing.orderFrontRegardless()
            AppLogger.log("OutputWindow: updated on displayID=\(displayID) target=\(NSStringFromRect(targetFrame)) actual=\(NSStringFromRect(existing.frame))")
            return
        }

        // Initialize with local zero origin on target screen, then apply exact global frame
        let win = PassiveOutputWindow(
            contentRect: NSRect(origin: .zero, size: targetFrame.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: resolved.screen
        )
        win.backgroundColor = .black
        win.isOpaque = true
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.hidesOnDeactivate = false
        win.isReleasedWhenClosed = false
        win.level = level
        win.collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .ignoresCycle,
            .fullScreenAuxiliary
        ]

        let view = MetalCompositorView(
            frame: NSRect(origin: .zero, size: targetFrame.size),
            device: device,
            frameStore: frameStore,
            config: config,
            displayID: displayID
        )
        view.autoresizingMask = [.width, .height]
        win.contentView = view
        win.setFrame(targetFrame, display: true)
        win.orderFrontRegardless()

        self.window = win
        self.metalView = view
        self.targetDisplayID = displayID
        AppLogger.log("OutputWindow: created on displayID=\(displayID) screen=\(resolved.screen?.localizedName ?? "nil") target=\(NSStringFromRect(targetFrame)) actual=\(NSStringFromRect(win.frame))")
    }

    func repositionIfNeeded(shieldingLevel: Bool) {
        guard let id = targetDisplayID, let win = window else { return }
        guard let resolved = resolveAppKitFrame(for: id) else { return }
        let level: NSWindow.Level = shieldingLevel
            ? NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            : .screenSaver
        win.level = level
        win.setFrame(resolved.frame, display: true)
        metalView?.frame = NSRect(origin: .zero, size: resolved.frame.size)
        win.orderFrontRegardless()
        AppLogger.log("OutputWindow: repositioned displayID=\(id) target=\(NSStringFromRect(resolved.frame)) actual=\(NSStringFromRect(win.frame))")
    }

    func hide() {
        metalView?.stop()
        window?.orderOut(nil)
        window = nil
        metalView = nil
        targetDisplayID = nil
    }

    deinit {
        hide()
    }
}
