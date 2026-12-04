import Foundation
import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controller = AppController()
    private var statusItem: NSStatusItem?
    private var controlWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        setupMainMenu()
        setupMenuBar()
        setupControlWindow()
        showControlWindow()

        controller.onStateChanged = { [weak self] in
            self?.rebuildStatusMenu()
        }
        controller.onSessionStarted = { [weak self] in
            self?.showControlWindow()
        }
        rebuildStatusMenu()

        // Ensure clean teardown on SIGINT / SIGTERM
        signal(SIGINT) { _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        signal(SIGTERM) { _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stopSessionSynchronously()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControlWindow()
        return true
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // Application menu (enables Cmd+Q while control panel is focused)
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let quitItem = NSMenuItem(
            title: "Refract Display を終了",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Window menu (enables Cmd+W / Cmd+M)
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "ウインドウ")
        windowMenu.addItem(NSMenuItem(
            title: "閉じる",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        ))
        windowMenu.addItem(NSMenuItem(
            title: "しまう",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        ))
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = makeMenuBarIcon()
            button.image?.accessibilityDescription = "Refract Display"
        }
        statusItem = item
    }

    /// Vector template icon matching the app icon's 3-panel triptych silhouette.
    private func makeMenuBarIcon() -> NSImage {
        let size = NSSize(width: 21, height: 15)
        let image = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            // Map the app icon's 1024x1024 triptych bounds (x: 184..840, y: 320..704) into 19x11pt
            let scale: CGFloat = 19.0 / 656.0
            let ox: CGFloat = 1.0 - 184.0 * scale
            let oy: CGFloat = 2.0 - 320.0 * scale

            func addRoundedPolygon(_ points: [CGPoint], radii: [CGFloat]) {
                let n = points.count
                let path = CGMutablePath()
                for i in 0..<n {
                    let prev = points[(i - 1 + n) % n]
                    let curr = points[i]
                    let next = points[(i + 1) % n]
                    let r = radii[i]

                    let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
                    let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
                    let len1 = hypot(v1.x, v1.y)
                    let len2 = hypot(v2.x, v2.y)
                    let d = min(r, len1 * 0.42, len2 * 0.42)

                    let pStart = CGPoint(x: (curr.x + v1.x / len1 * d) * scale + ox,
                                         y: (curr.y + v1.y / len1 * d) * scale + oy)
                    let pCtrl = CGPoint(x: curr.x * scale + ox, y: curr.y * scale + oy)
                    let pEnd = CGPoint(x: (curr.x + v2.x / len2 * d) * scale + ox,
                                       y: (curr.y + v2.y / len2 * d) * scale + oy)
                    if i == 0 {
                        path.move(to: pStart)
                    } else {
                        path.addLine(to: pStart)
                    }
                    path.addQuadCurve(to: pEnd, control: pCtrl)
                }
                path.closeSubpath()
                ctx.addPath(path)
            }

            ctx.setFillColor(NSColor.black.cgColor)
            addRoundedPolygon(
                [CGPoint(x: 184, y: 320), CGPoint(x: 306, y: 352), CGPoint(x: 306, y: 672), CGPoint(x: 184, y: 704)],
                radii: [28, 22, 22, 28]
            )
            addRoundedPolygon(
                [CGPoint(x: 344, y: 356), CGPoint(x: 680, y: 356), CGPoint(x: 680, y: 668), CGPoint(x: 344, y: 668)],
                radii: [30, 30, 30, 30]
            )
            addRoundedPolygon(
                [CGPoint(x: 718, y: 352), CGPoint(x: 840, y: 320), CGPoint(x: 840, y: 704), CGPoint(x: 718, y: 672)],
                radii: [22, 28, 28, 22]
            )
            ctx.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func rebuildStatusMenu() {
        let menu = NSMenu()

        menu.addItem(makeStatusHeaderItem(title: controller.statusMessage, isRunning: controller.isRunning))
        menu.addItem(.separator())

        let toggleItem = NSMenuItem(
            title: controller.isRunning ? "停止" : "開始",
            action: #selector(menuToggleSession),
            keyEquivalent: controller.isRunning ? "\u{1B}" : ""
        )
        if controller.isRunning {
            toggleItem.keyEquivalentModifierMask = [.control, .option, .command]
        }
        toggleItem.target = self
        menu.addItem(toggleItem)

        let panelItem = NSMenuItem(title: "コントロールパネルを表示", action: #selector(menuShowControlPanel), keyEquivalent: ",")
        panelItem.target = self
        menu.addItem(panelItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "終了（仮想ディスプレイを破棄）", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    private func makeStatusHeaderItem(title: String, isRunning: Bool) -> NSMenuItem {
        let item = NSMenuItem()
        let container = NSView()

        let dotConfig = NSImage.SymbolConfiguration(pointSize: 7, weight: .regular)
        let dotView = NSImageView()
        dotView.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(dotConfig)
        dotView.contentTintColor = isRunning ? .systemGreen : .secondaryLabelColor
        dotView.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(dotView)
        container.addSubview(label)
        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            dotView.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4)
        ])
        container.frame = NSRect(origin: .zero, size: container.fittingSize)
        item.view = container
        return item
    }

    private func setupControlWindow() {
        let contentView = ControlPanelView(controller: controller)
        let hosting = NSHostingController(rootView: contentView)

        let window = NSWindow(contentViewController: hosting)
        window.title = "Refract Display"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        self.controlWindow = window
    }

    private func showControlWindow() {
        guard let window = controlWindow else { return }

        if controller.isRunning, let primaryID = controller.primaryVirtualDisplayID {
            let appKitBounds: NSRect
            if let screen = DisplayDetector.screen(for: primaryID) {
                appKitBounds = screen.frame
            } else {
                appKitBounds = DisplayDetector.appKitRect(fromCGRect: CGDisplayBounds(primaryID))
            }
            if appKitBounds.width > 0 && appKitBounds.height > 0 {
                let winSize = window.frame.size
                let origin = CGPoint(
                    x: appKitBounds.midX - winSize.width * 0.5,
                    y: appKitBounds.midY - winSize.height * 0.5
                )
                window.setFrameOrigin(origin)
            }
        }

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func menuToggleSession() {
        Task {
            if controller.isRunning {
                await controller.stopSession()
            } else {
                await controller.startSession()
                if !controller.isRunning {
                    showControlWindow()
                }
            }
        }
    }

    @objc private func menuShowControlPanel() {
        showControlWindow()
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }
}
