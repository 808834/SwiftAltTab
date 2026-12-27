import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controller = SwitcherController()
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("开机自启：\(LaunchAtLogin.description)   运行位置：\(LaunchAtLogin.currentLocation)")
        controller.start()
        setupStatusItem()
        setupDebugChannel()
        checkPermissions()

        // 辅助功能就绪后才启动窗口模型（AX 枚举与 MRU 全依赖它）
        if Permissions.accessibilityGranted {
            WindowStore.shared.start()
        }

        // 调试模式：免热键自动呼出切换器
        if CommandLine.arguments.contains("--debug") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.controller.showFromMenu()
            }
        }
        // 调试模式：呼出面板并把面板内容导出为 PNG，用于核对布局
        if CommandLine.arguments.contains("--export-panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.controller.showFromMenu()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                self?.controller.exportPanelImage(to: Log.directory + "/panel.png")
                NSApp.terminate(nil)
            }
        }
    }

    /// 调试通道：收到分布式通知就把运行中实例的 MRU 写到文件。
    /// 排查「顺序不对」这类问题必须看**活着的进程**的状态 ——
    /// 再启动一个进程只会得到一份全新 bootstrap 出来的顺序，看不到真正的问题。
    // DistributedNotificationCenter 是跨用户的；把通知名按用户名隔离，
    // 避免另一登录用户的 SwiftAltTab 实例响应本用户的诊断命令。
    private static let notificationScope = NSUserName()
    static let dumpNotification = Notification.Name(
        "com.junru.SwiftAltTab.dumpMRU.\(notificationScope)")
    static let reconcileNotification = Notification.Name(
        "com.junru.SwiftAltTab.reconcile.\(notificationScope)")

    /// 默认路径仅供命令行请求方使用；实际响应路径通过通知 userInfo 传入，
    /// 避免不同诊断请求共用固定的 MRU 转储文件。
    static var dumpPath: String { Log.directory + "/mru-\(getpid()).txt" }

    private func setupDebugChannel() {
        DistributedNotificationCenter.default().addObserver(
            forName: Self.dumpNotification, object: nil, queue: .main
        ) { note in
            let path = (note.userInfo?["responsePath"] as? String) ?? Self.dumpPath
            try? WindowStore.shared.dumpMRU().write(toFile: path,
                                                    atomically: true, encoding: .utf8)
        }
        // 单独触发一次全量对账，用于隔离「对账是否会打乱 MRU 顺序」
        DistributedNotificationCenter.default().addObserver(
            forName: Self.reconcileNotification, object: nil, queue: .main
        ) { _ in WindowStore.shared.reconcileAll() }
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// 退出前把 MRU 顺序落盘，下次启动才能接着用
    func applicationWillTerminate(_ notification: Notification) {
        WindowStore.shared.persistNow()
    }

    // MARK: - 菜单栏状态项

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self

        let show = NSMenuItem(title: "显示切换器", action: #selector(showSwitcher), keyEquivalent: "")
        show.target = self
        menu.addItem(show)

        menu.addItem(.separator())

        let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        status.isEnabled = false
        status.tag = Self.statusMenuItemTag
        menu.addItem(status)

        let launch = NSMenuItem(title: "开机自启", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launch.target = self
        launch.tag = Self.launchItemTag
        menu.addItem(launch)

        let dock = NSMenuItem(title: "再次点击 Dock 图标最小化", action: #selector(toggleDockMinimize), keyEquivalent: "")
        dock.target = self
        dock.state = DockClickMinimizer.isEnabled ? .on : .off
        menu.addItem(dock)

        let dockHover = NSMenuItem(title: "悬停 Dock 图标预览窗口", action: #selector(toggleDockHoverPreview), keyEquivalent: "")
        dockHover.target = self
        dockHover.state = DockHoverPreviewController.isEnabled ? .on : .off
        menu.addItem(dockHover)

        let edgeTabs = NSMenuItem(title: "集成 Edge 最近 3 个标签页", action: #selector(toggleEdgeTabs), keyEquivalent: "")
        edgeTabs.target = self
        edgeTabs.state = EdgeTabStore.isEnabled ? .on : .off
        menu.addItem(edgeTabs)

        let perm = NSMenuItem(title: "权限设置…", action: #selector(showOnboarding), keyEquivalent: "")
        perm.target = self
        menu.addItem(perm)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 SwiftAltTab", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
        updateStatusIcon()
    }

    private static let statusMenuItemTag = 1001
    private static let launchItemTag = 1002

    /// 缺少辅助功能权限时把菜单栏图标染成橙色，作为持续可见的提示
    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let ok = Permissions.accessibilityGranted
        button.image = NSImage(systemSymbolName: ok ? "rectangle.on.rectangle"
                                                    : "exclamationmark.triangle.fill",
                               accessibilityDescription: "SwiftAltTab")
        button.contentTintColor = ok ? nil : .systemOrange
        button.toolTip = ok ? "SwiftAltTab" : "SwiftAltTab — 缺少「辅助功能」权限，点击查看"
    }

    @objc private func showSwitcher() { controller.showFromMenu() }

    @objc private func toggleDockMinimize(_ sender: NSMenuItem) {
        DockClickMinimizer.isEnabled.toggle()
        sender.state = DockClickMinimizer.isEnabled ? .on : .off
    }

    @objc private func toggleDockHoverPreview(_ sender: NSMenuItem) {
        DockHoverPreviewController.isEnabled.toggle()
        sender.state = DockHoverPreviewController.isEnabled ? .on : .off
    }

    @objc private func toggleEdgeTabs(_ sender: NSMenuItem) {
        EdgeTabStore.isEnabled.toggle()
        sender.state = EdgeTabStore.isEnabled ? .on : .off
    }

    @objc private func showOnboarding() { OnboardingWindowController.shared.show() }

    /// 开机自启开关。待批准状态下点击不切换开关，而是把用户送到系统设置去批准。
    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        switch LaunchAtLogin.state {
        case .requiresApproval:
            LaunchAtLogin.openLoginItemsSettings()
        case .enabled:
            LaunchAtLogin.set(false)
        case .disabled:
            LaunchAtLogin.set(true)
        case .unavailable:
            break   // 菜单项此时已置灰，正常点不到
        }
        refreshLaunchItem(sender)
    }

    /// 勾选态反映系统的真实状态，而不是本地记录的意图 ——
    /// 用户可能在系统设置里手动关掉了它。
    private func refreshLaunchItem(_ item: NSMenuItem) {
        switch LaunchAtLogin.state {
        case .enabled:
            item.title = "开机自启"
            item.state = .on
            item.isEnabled = true
            item.toolTip = nil
        case .disabled:
            item.title = "开机自启"
            item.state = .off
            item.isEnabled = true
            item.toolTip = nil
        case .requiresApproval:
            item.title = "开机自启（待系统批准…）"
            item.state = .mixed
            item.isEnabled = true
            item.toolTip = "已注册但尚未获批准，点击打开系统「登录项」设置"
        case .unavailable(let reason):
            item.title = "开机自启（\(reason)）"
            item.state = .off
            item.isEnabled = false
            item.toolTip = "当前运行位置：\(LaunchAtLogin.currentLocation)\n"
                + "自启注册的是具体路径，在构建产物目录开启会注册到随时被覆盖的开发版本。"
        }
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    // MARK: - 权限

    /// 辅助功能是硬性必需（AX 窗口模型与可靠热键都依赖它）；
    /// 屏幕录制是可选的（只影响缩略图预览），所以启动时只在缺少辅助功能时才打扰用户。
    private func checkPermissions() {
        guard !Permissions.accessibilityGranted else { return }

        OnboardingWindowController.shared.show()
        Permissions.waitForAccessibility { [weak self] in
            NSLog("SwiftAltTab: 已获得辅助功能授权，启动窗口模型")
            self?.updateStatusIcon()
            WindowStore.shared.start()
        }
    }
}

// MARK: - 菜单打开时刷新运行状态

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        updateStatusIcon()
        guard let item = menu.item(withTag: Self.statusMenuItemTag) else { return }
        let windows = WindowStore.shared.mru.count
        item.title = "输入方式：\(controller.inputModeDescription)   ·   \(windows) 个窗口"

        if let launch = menu.item(withTag: Self.launchItemTag) { refreshLaunchItem(launch) }
    }
}
