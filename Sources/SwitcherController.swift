import AppKit
import CoreGraphics

/// 切换器状态机：呼出面板 → 键盘导航 → 切换 / 取消。
///
/// 与旧实现的关键差别：
/// - 数据来自 `WindowStore` 的 MRU 快照，**默认选中第 2 项**（上一个窗口），
///   这样「按住 Option 敲一下 Tab 松开」就能回到上一个窗口 —— Alt+Tab 的核心手感。
/// - 快照只在 idle → showing 时取一次，之后按 Tab 不重新枚举，列表不会在眼前跳动。
/// - 面板复用单例，`NSWindowDelegate` 取代了每次都注册且从不移除的 NotificationCenter 观察者。
final class SwitcherController: NSObject {

    private let input = InputCoordinator()
    private let watchdog = ModifierWatchdog()

    private var panel: SwitcherPanel?
    private var grid: WindowGridView?
    private var scrollView: NSScrollView?
    private var cards: [WindowCardView] = []
    private var selectedIndex = 0
    private var previousFrontmost: NSRunningApplication?
    /// `holdReleased` 可能同时来自 event tap 和 watchdog，用它保证 confirm 只跑一次
    private var confirmGuard = false

    private(set) var isVisible = false

    /// 单行最多铺多宽（超出则换行），以及最多显示几行（超出则滚动）
    private let maxVisibleRows = 4

    // MARK: - 启动

    func start() {
        input.isPanelVisible = { [weak self] in self?.isVisible ?? false }
        input.onEvent = { [weak self] event in self?.handle(event) }
        input.onModeChange = { [weak self] _ in self?.cancel() }
        input.start()

        watchdog.onReleased = { [weak self] in self?.confirm() }

        // 切 Space 时面板必须撤掉，否则会残留在旧空间
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.cancel() }
    }

    var inputModeDescription: String { input.mode.description }

    // MARK: - 事件入口

    private func handle(_ event: HotkeyEvent) {
        switch event {
        case .trigger(let action):
            let forward = action == .cycleForward
            if isVisible { moveSelection(forward ? 1 : -1) }
            else { show(forward: forward, hold: .maskAlternate) }

        case .navigate(let key):
            guard isVisible else { return }
            switch key {
            case .previous:      moveSelection(-1)
            case .next:          moveSelection(1)
            case .rowUp:         moveRow(-1)
            case .rowDown:       moveRow(1)
            case .escape:        cancel()
            case .confirm:       confirm()
            case .digit(let n):  selectIndex(n)
            }

        case .holdReleased:
            confirm()

        case .abort:
            cancel()
        }
    }

    /// 菜单栏「显示切换器」入口。
    ///
    /// 注意 hold 传空：这条路径下用户没有按住 Option，
    /// 若照常启动 ModifierWatchdog，它会立刻判定「持有键已松开」而秒关面板。
    func showFromMenu() {
        guard !isVisible else { return }
        show(forward: true, hold: [])
    }

    // MARK: - 导航

    private func moveSelection(_ direction: Int) {
        guard !cards.isEmpty else { return }
        selectedIndex = (selectedIndex + direction + cards.count) % cards.count
        updateSelection()
    }

    /// 上下键在行之间移动：取当前卡片的水平中心，在目标行里选水平位置最接近的一张。
    /// 卡片宽度不一，所以不能按列号平移。单行时上下键无效。
    private func moveRow(_ delta: Int) {
        guard let grid, !cards.isEmpty, grid.rowCount() > 1 else { return }
        guard let row = grid.rowIndex(ofCard: selectedIndex) else { return }
        let centerX = cards[selectedIndex].frame.midX
        let targetRow = (row + delta + grid.rowCount()) % grid.rowCount()
        guard let target = grid.card(inRow: targetRow, nearestTo: centerX) else { return }
        selectedIndex = target
        updateSelection()
    }

    private func selectIndex(_ index: Int) {
        guard !cards.isEmpty else { return }
        selectedIndex = min(max(index, 0), cards.count - 1)
        updateSelection()
    }

    private func updateSelection() {
        for (i, card) in cards.enumerated() { card.setHighlighted(i == selectedIndex) }
        guard cards.indices.contains(selectedIndex) else { return }
        // 选中项滚出视野时自动滚入
        cards[selectedIndex].scrollToVisible(cards[selectedIndex].bounds.insetBy(dx: -12, dy: -12))
    }

    // MARK: - 确认 / 取消

    private func confirm() {
        guard isVisible, !confirmGuard else { return }
        confirmGuard = true
        let target = cards.indices.contains(selectedIndex) ? cards[selectedIndex].entry : nil
        hidePanel()
        if let target { WindowStore.shared.activate(target) }
    }

    private func cancel() {
        guard isVisible else { return }
        confirmGuard = true
        hidePanel()
        previousFrontmost?.activate(options: [.activateIgnoringOtherApps])
    }

    // MARK: - 呼出

    private func show(forward: Bool, hold: CGEventFlags) {
        guard WindowStore.shared.isReady else {
            // 权限还没到位，引导用户
            OnboardingWindowController.shared.show()
            return
        }
        let windows = WindowStore.shared.snapshotForSwitcher()
        guard windows.count > 1 else { return }

        previousFrontmost = NSWorkspace.shared.frontmostApplication
        // 面板显示期间冻结 MRU，否则自身的切换动作会实时重排列表
        WindowStore.shared.freezeOrdering = true
        isVisible = true
        confirmGuard = false

        buildPanel(windows: windows)

        // Windows Alt+Tab 语义：
        // 前进 → 默认选中 MRU[1]（上一个窗口），按一次松开就是在两个窗口间来回切
        // 后退 → 默认选中最后一项
        selectedIndex = forward ? min(1, cards.count - 1) : cards.count - 1
        updateSelection()

        // 只有「按住修饰键呼出」的路径才需要松开确认的兜底轮询；
        // 菜单呼出时 hold 为空，靠 Esc / Return / 点击结束
        if !hold.isEmpty { watchdog.start(hold: hold) }
    }

    // MARK: - 面板构建

    private func buildPanel(windows: [AXWindow]) {
        let screen = targetScreen()
        let visible = screen.visibleFrame
        let pad: CGFloat = 16
        let maxContentWidth = max(visible.width - 120, 600)

        cards = windows.map { WindowCardView(entry: $0) }
        let grid = WindowGridView(cards: cards)
        self.grid = grid

        // 单行放得下就单行；放不下按 maxContentWidth 流式换行
        let contentWidth: CGFloat
        if grid.singleRowWidth() <= maxContentWidth {
            contentWidth = grid.layoutCards(maxWidth: .greatestFiniteMagnitude).width
        } else {
            contentWidth = grid.layoutCards(maxWidth: maxContentWidth).width
        }
        let gridSize = grid.frame.size

        // 超过 maxVisibleRows 行则滚动，不再截断窗口列表
        let maxGridHeight = grid.rowHeight() * CGFloat(maxVisibleRows)
        let gridViewportHeight = min(gridSize.height, maxGridHeight)
        // 需要竖向滚动条时留出右侧空档，否则最宽那一行的卡片会压在滚动条底下
        let needsScroll = gridSize.height > maxGridHeight
        let scrollWidth = contentWidth + (needsScroll ? 14 : 0)

        let hint = NSTextField(labelWithString:
            "Tab / ← → 切换   ·   ↑ ↓ 换行   ·   松开 Option 确认   ·   Esc 取消   ·   1-9 直达")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center
        let hintHeight = hint.fittingSize.height

        // 屏幕录制是可选权限，缺了只是没有预览图，所以做成一条低调提示
        let notice: NSButton?
        if !Permissions.screenRecordingGranted {
            let button = NSButton(title: "未授予「屏幕录制」权限，预览图以应用图标代替 — 点此设置",
                                  target: self, action: #selector(openScreenRecordingSettings))
            button.bezelStyle = .inline
            button.font = .systemFont(ofSize: 11, weight: .medium)
            button.contentTintColor = .controlAccentColor
            button.isBordered = false
            notice = button
        } else {
            notice = nil
        }
        let noticeHeight = notice?.fittingSize.height ?? 0

        let innerWidth = max(scrollWidth, hint.fittingSize.width, notice?.fittingSize.width ?? 0)
        let innerHeight = gridViewportHeight + 10 + hintHeight
            + (notice != nil ? 6 + noticeHeight : 0)

        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0,
                                                    width: innerWidth + pad * 2,
                                                    height: innerHeight + pad * 2))
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active
        root.wantsLayer = true
        root.layer?.cornerRadius = 20
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor

        // 自下而上：提示 → 权限横幅 → 网格
        var y = pad
        hint.frame = NSRect(x: pad, y: y, width: innerWidth, height: hintHeight)
        root.addSubview(hint)
        y += hintHeight

        if let notice {
            y += 6
            notice.frame = NSRect(x: pad, y: y, width: innerWidth, height: noticeHeight)
            root.addSubview(notice)
            y += noticeHeight
        }
        y += 10

        // 卡片总宽可能窄于提示文字，此时把网格居中而不是左对齐
        let gridX = pad + (innerWidth - scrollWidth) / 2
        let scroll = NSScrollView(frame: NSRect(x: gridX, y: y, width: scrollWidth, height: gridViewportHeight))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = needsScroll
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.documentView = grid
        root.addSubview(scroll)
        scrollView = scroll

        let panel = SwitcherPanel(contentRect: root.bounds,
                                  styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        panel.acceptsKey = input.panelNeedsKeyWindow
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.contentView = root
        panel.delegate = self          // 取代旧的 NotificationCenter 观察者，随 panel 释放自动失效
        self.panel = panel

        var frame = panel.frame
        frame.origin.x = visible.midX - frame.width / 2
        frame.origin.y = visible.midY - frame.height / 2
        panel.setFrame(frame, display: false)

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }
        // 只有 Carbon 降级模式需要抢键盘焦点；tap 模式下面板保持非 key
        if panel.acceptsKey { panel.makeKey() }
    }

    /// 面板显示在鼠标所在的屏幕上（旧实现固定用 NSScreen.main，多显示器下位置是错的）
    private func targetScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    private func hidePanel() {
        watchdog.stop()
        isVisible = false
        WindowStore.shared.freezeOrdering = false
        cards = []
        grid = nil
        scrollView = nil

        guard let panel else { return }
        self.panel = nil
        panel.delegate = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.09
            panel.animator().alphaValue = 0
        } completionHandler: {
            panel.orderOut(nil)
        }
        // 面板关闭后顺手对账一次，让下次呼出的列表是最新的
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            WindowStore.shared.reconcileAll()
        }
    }

    // MARK: - 调试导出（自渲染面板内容，用于核对布局）

    func exportPanelImage(to path: String) {
        guard let panel, let root = panel.contentView else {
            print("面板未显示，无法导出")
            return
        }
        let bounds = root.bounds
        guard let rep = root.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        root.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        Log.ensureDirectory()
        try? png.write(to: URL(fileURLWithPath: path))
        print("已导出面板 \(Int(bounds.width))×\(Int(bounds.height)) → \(path)")
    }

    // MARK: - 权限

    @objc private func openScreenRecordingSettings() {
        cancel()
        Permissions.requestScreenRecording()
        Permissions.openScreenRecordingSettings()
    }
}

// MARK: - NSWindowDelegate

extension SwitcherController: NSWindowDelegate {
    /// 仅在 Carbon 降级模式（面板是 key window）下会触发：点了别处就当取消
    func windowDidResignKey(_ notification: Notification) {
        guard isVisible else { return }
        cancel()
    }
}
