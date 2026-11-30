import AppKit
import Carbon
import Combine
import OSLog
import ServiceManagement

enum LoginLaunch {
    static func startsInBackground(event: NSAppleEventDescriptor?, loginEnabled: Bool) -> Bool {
        guard let event else { return loginEnabled }
        return event.eventClass == AEEventClass(kCoreEventClass)
            && event.eventID == AEEventID(kAEOpenApplication)
            && event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == AEKeyword(keyAELaunchedAsLogInItem)
    }
}

@main
@MainActor
final class EdgeProfileDockApp: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let model = AppModel()
    private let logger = Logger(subsystem: WindowDock.managerBundleIdentifier, category: "管理窗口")
    private var statusItem: NSStatusItem?
    private var managerWindow: NSWindow?
    private var appearanceObservation: AnyCancellable?

    static func main() {
        let application = NSApplication.shared
        let delegate = EdgeProfileDockApp()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.bootstrap()
        NSApp.mainMenu = Self.mainMenu()
        applyAppearance(model.appearance)
        appearanceObservation = model.$appearance
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] in self?.applyAppearance($0) }

        let event = NSAppleEventManager.shared().currentAppleEvent
        if !LoginLaunch.startsInBackground(event: event, loginEnabled: SMAppService.mainApp.status == .enabled) {
            showManager()
        }
    }

    /// 按设置切换程序坞图标和菜单栏图标，立即生效。
    private func applyAppearance(_ appearance: AppearanceSettings) {
        if appearance.showInMenuBar {
            if statusItem == nil { statusItem = makeStatusItem() }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }

        let policy: NSApplication.ActivationPolicy = appearance.showInDock ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        let wasActive = NSApp.isActive
        NSApp.setActivationPolicy(policy)
        logger.info("显示方式：程序坞 \(appearance.showInDock, privacy: .public)，菜单栏 \(appearance.showInMenuBar, privacy: .public)，切换时在前台 \(wasActive, privacy: .public)")
        guard policy == .accessory, let window = managerWindow, window.isVisible else { return }
        if wasActive {
            // 应用仍在前台时，程序坞要等它失去前台才移除图标（之前要关掉管理窗才消失）。
            // 先短暂让出前台，等程序坞移除图标后再把管理窗带回来。
            NSApp.deactivate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                Self.bringBack(window)
            }
        } else {
            DispatchQueue.main.async { Self.bringBack(window) }
        }
    }

    /// 后台应用不一定能重新取得前台，至少保证管理窗显示在最前。
    private static func bringBack(_ window: NSWindow) {
        guard window.isVisible else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        if !NSApp.isActive { window.orderFrontRegardless() }
    }

    private func makeStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = Self.menuBarIcon()
            button.toolTip = "EdgeProfileDock"
            button.setAccessibilityLabel("EdgeProfileDock")
        }
        let menu = NSMenu(title: "EdgeProfileDock")
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        return item
    }

    /// 在程序坞显示时，应用成为普通前台应用，需要自己的菜单栏菜单。
    private static func mainMenu() -> NSMenu {
        let main = NSMenu()
        let appMenu = NSMenu(title: "EdgeProfileDock")
        appMenu.addItem(withTitle: "关于 EdgeProfileDock",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 EdgeProfileDock", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 EdgeProfileDock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for submenu in [appMenu, windowMenu] {
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            main.addItem(item)
        }
        NSApp.windowsMenu = windowMenu
        return main
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        add(model.windowMonitor.isEnabled ? "暂停窗口监听" : "启用窗口监听", action: #selector(toggleMonitoring), to: menu)
        return menu
    }

    private static func menuBarIcon() -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let icon = NSImage(size: size, flipped: false) { bounds in
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            let transform = NSAffineTransform()
            transform.translateX(by: bounds.minX, yBy: bounds.minY)
            transform.scaleX(by: bounds.width / size.width, yBy: bounds.height / size.height)
            transform.concat()

            let mark = NSBezierPath()
            mark.move(to: NSPoint(x: 11.5, y: 13))
            mark.line(to: NSPoint(x: 3, y: 13))
            mark.line(to: NSPoint(x: 3, y: 3))
            mark.line(to: NSPoint(x: 11.5, y: 3))
            mark.move(to: NSPoint(x: 3, y: 8))
            mark.line(to: NSPoint(x: 13.5, y: 8))
            mark.move(to: NSPoint(x: 11, y: 10.5))
            mark.line(to: NSPoint(x: 13.5, y: 8))
            mark.line(to: NSPoint(x: 11, y: 5.5))
            mark.lineWidth = 2
            mark.lineCapStyle = .round
            mark.lineJoinStyle = .round
            NSColor.black.setStroke()
            mark.stroke()
            return true
        }
        icon.isTemplate = true
        icon.accessibilityDescription = "EdgeProfileDock"
        return icon
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.windowMonitor.checkAccessibility()
        model.refreshLoginItemStatus()
        if model.needsDataAccess { model.refreshProfiles() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showManager()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === managerWindow else { return }
        managerWindow = nil
        DispatchQueue.main.async {
            window.contentViewController = nil
            window.contentView = nil
        }
    }

    private func showManager() {
        let window: NSWindow
        if let managerWindow {
            window = managerWindow
        } else {
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 760),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.identifier = NSUserInterfaceItemIdentifier("manager")
            window.title = "EdgeProfileDock"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentViewController = ManagerViewController(model: model)
            window.contentMinSize = NSSize(width: 555, height: 690)
            window.setContentSize(NSSize(width: 620, height: 760))
            window.center()
            managerWindow = window
        }

        model.windowMonitor.checkAccessibility()
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let monitor = model.windowMonitor
        monitor.checkAccessibility()
        menu.removeAllItems()
        let status = NSMenuItem(title: monitor.activityDescription, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        add("打开 EdgeProfileDock", action: #selector(openManager(_:)), to: menu)
        add(monitor.isEnabled ? "暂停窗口监听" : "启用窗口监听", action: #selector(toggleMonitoring), to: menu)
        if !monitor.hasAccessibility {
            add("打开辅助功能设置…", action: #selector(openAccessibilitySettings), to: menu)
        }
        if model.needsDataAccess {
            add("授权读取 Edge 资料…", action: #selector(requestDataAccess), to: menu)
        }
        menu.addItem(.separator())
        add("退出 EdgeProfileDock", action: #selector(quit), to: menu)
    }

    private func add(_ title: String, action: Selector, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = true
        menu.addItem(item)
    }

    @objc private func openManager(_ sender: NSMenuItem) {
        // 菜单收起后再激活窗口，避免菜单恢复原前台应用。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showManager()
            self.logger.info("已从菜单栏打开管理窗口")
        }
    }

    @objc private func toggleMonitoring() { model.windowMonitor.isEnabled.toggle() }
    @objc private func requestDataAccess() {
        DispatchQueue.main.async { [weak self] in
            self?.showManager()
            self?.model.requestDataAccess()
        }
    }
    @objc private func openAccessibilitySettings() { model.windowMonitor.openAccessibilitySettings() }
    @objc private func quit() { NSApp.terminate(nil) }
}
