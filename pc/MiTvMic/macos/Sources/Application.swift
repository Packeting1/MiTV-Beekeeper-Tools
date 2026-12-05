import AppKit
import Combine
import CoreServices
import ServiceManagement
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
    private let loginItem = SMAppService.mainApp
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var phaseSubscription: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let loginLaunch = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
                == DescType(keyAELaunchedAsLogInItem)
        installMainMenu()
        installStatusItem()
        receiver.startIfEnabled()
        if !loginLaunch { openWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openWindow()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        receiver.refreshAudioDevice()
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
            button?.toolTip = "MiTvMic · \(phase.title)"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildStatusMenu(menu)
    }

    private func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: receiver.phase.title, action: nil, keyEquivalent: "").isEnabled = false
        add("打开 MiTvMic", action: #selector(openWindow), to: menu)
        let receiving = receiver.phase.isStreaming
        add(receiving ? "停止接收" : "开始接收", action: #selector(toggleReception), to: menu).isEnabled =
            receiving || (!receiver.busy && receiver.selected != nil)
        menu.addItem(.separator())

        let status = loginItem.status
        let awaitingApproval = status == .requiresApproval
        let title = awaitingApproval ? "登录时启动（待允许）" : "登录时启动"
        add(title, action: #selector(toggleLoginItem), to: menu).state =
            status == .enabled || awaitingApproval ? .on : .off
        if awaitingApproval {
            add("打开登录项设置…", action: #selector(openLoginSettings), to: menu)
        }

        menu.addItem(.separator())
        add("退出 MiTvMic", action: #selector(NSApplication.terminate(_:)), key: "q", to: menu).target = NSApp
    }

    @objc private func openWindow() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ReceiverView(receiver: receiver)))
            window.title = "MiTvMic for Mac"
            window.identifier = NSUserInterfaceItemIdentifier("receiver")
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 740, height: 476)
            window.setContentSize(NSSize(width: 824, height: 505))
            window.center()
            window.setFrameAutosaveName("MiTvMicReceiver")
            window.delegate = self
            self.window = window
        }
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        activate()
    }

    @objc private func toggleReception() {
        if receiver.phase.isStreaming { receiver.stop() }
        else { receiver.start() }
    }

    @objc private func toggleLoginItem() {
        let status = loginItem.status
        let disabling = status == .enabled || status == .requiresApproval
        do {
            if disabling { try loginItem.unregister() }
            else { try loginItem.register() }
        } catch {
            if !disabling && loginItem.status == .requiresApproval { return }
            let alert = NSAlert()
            alert.messageText = "无法更改登录时启动"
            alert.informativeText = error.localizedDescription
                + "\n\n如果应用仍在下载目录或 dist 目录，请先把它移到「应用程序」文件夹再试。"
            alert.addButton(withTitle: "好")
            activate()
            alert.runModal()
        }
    }

    @objc private func openLoginSettings() {
        SMAppService.openSystemSettingsLoginItems()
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
