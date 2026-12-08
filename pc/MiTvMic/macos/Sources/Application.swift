import AppKit
import Combine
import CoreServices
import SwiftUI

@main
enum MiTvMicApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let controller = ApplicationController()
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}

@MainActor
final class ApplicationController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let receiver = ReceiverModel()
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var phaseSubscription: AnyCancellable?
    private var menuBarSubscription: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let loginLaunch = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
                == DescType(keyAELaunchedAsLogInItem)
        installMainMenu()
        // 与 Windows 一致：菜单栏图标默认不显示，在「选择电视」页勾选后才出现。
        menuBarSubscription = receiver.$showMenuBar.removeDuplicates().sink { [weak self] show in
            if show { self?.installStatusItem() } else { self?.removeStatusItem() }
        }
        receiver.startIfEnabled()
        if !loginLaunch { openWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openWindow()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        receiver.refreshAudioDevice()
        receiver.refreshLoginItem()
    }

    func applicationWillTerminate(_ notification: Notification) {
        receiver.shutdown()
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard self?.window?.isVisible == false else { return }
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func installStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu(title: "MiTvMic")
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item
        rebuildStatusMenu(menu)

        phaseSubscription = receiver.$phase.removeDuplicates().sink { [weak self] phase in
            let button = self?.statusItem?.button
            button?.image = NSImage(systemSymbolName: phase == .receiving ? "mic.fill" : "mic",
                                    accessibilityDescription: "MiTvMic")
            button?.setAccessibilityLabel("MiTvMic")
            button?.toolTip = "MiTvMic 电视麦克风 · \(phase.title)"
        }
    }

    private func removeStatusItem() {
        phaseSubscription = nil
        if let item = statusItem { NSStatusBar.system.removeStatusItem(item) }
        statusItem = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildStatusMenu(menu)
    }

    // 菜单项与 Windows 托盘一致，另加 macOS 惯例的「退出」。
    private func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        add("打开 MiTvMic", action: #selector(openWindow), to: menu)
        add(receiver.enabled ? "暂停推流" : "恢复推流", action: #selector(toggleStreaming), to: menu)
        menu.addItem(.separator())
        add(receiver.serviceRunning ? "停止后台进程" : "启动后台进程", action: #selector(toggleService), to: menu)
        add("退出 MiTvMic", action: #selector(NSApplication.terminate(_:)), key: "q", to: menu).target = NSApp
    }

    @objc private func openWindow() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ReceiverView(receiver: receiver)))
            window.title = "MiTvMic 电视麦克风"
            window.identifier = NSUserInterfaceItemIdentifier("receiver")
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 740, height: 500))
            window.center()
            window.delegate = self
            self.window = window
        }
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        activate()
    }

    @objc private func toggleStreaming() {
        receiver.setEnabled(!receiver.enabled)
    }

    @objc private func toggleService() {
        receiver.setServiceRunning(!receiver.serviceRunning)
    }

    private func activate() {
        if #available(macOS 14, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
    }

    private func installMainMenu() {
        let menu = NSMenu()
        let application = NSMenu(title: "MiTvMic")
        add("关于 MiTvMic", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), to: application)
            .target = NSApp
        application.addItem(.separator())
        add("退出 MiTvMic", action: #selector(NSApplication.terminate(_:)), key: "q", to: application).target = NSApp
        menu.addItem(NSMenuItem())
        menu.items[0].submenu = application

        let edit = NSMenu(title: "编辑")
        for (title, action, key) in [
            ("撤销", "undo:", "z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"),
            ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a"),
        ] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        menu.addItem(NSMenuItem())
        menu.items[1].submenu = edit

        let windows = NSMenu(title: "窗口")
        add("打开 MiTvMic", action: #selector(openWindow), to: windows)
        windows.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(NSMenuItem())
        menu.items[2].submenu = windows
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windows
    }

    @discardableResult
    private func add(_ title: String, action: Selector, key: String = "", to menu: NSMenu) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }
}
