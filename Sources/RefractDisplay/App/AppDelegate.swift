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
            button.image = NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: "Refract Display")
            button.image?.isTemplate = true
        }
        statusItem = item
    }

    private func rebuildStatusMenu() {
        let menu = NSMenu()

        let statusLine = NSMenuItem(title: controller.statusMessage, action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())

        let toggleTitle = controller.isRunning ? "停止 (⌃⌥⌘Esc)" : "開始"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuToggleSession), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        let panelItem = NSMenuItem(title: "コントロールパネルを表示", action: #selector(menuShowControlPanel), keyEquivalent: ",")
        panelItem.target = self
        menu.addItem(panelItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "終了（仮想ディスプレイを破棄）", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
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
