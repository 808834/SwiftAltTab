import AppKit
import CoreGraphics

/// 切换器状态机：呼出会话（默认 120 ms 静默待显）→ 键盘导航 → 切换 / 取消。
///
/// 关键设计：
/// - 数据来自 `WindowStore` 的 MRU 快照，**默认选中第 2 项**（上一个窗口），
///   这样「按住 Option 敲一下 Tab 松开」就能回到上一个窗口 —— Alt+Tab 的核心手感。
/// - **快速盲切零闪烁**：首次 `Option+Tab` 先进入 `120 ms` 待显期（冻结快照并计算目标下标，但不构建面板）；
///   在此期间松开 `Option` 直接完成窗口切换，不创建也不闪现面板；按住超过 `120 ms` 或继续按第 2 下 `Tab` /
///   导航键时立即构建并弹出面板。
/// - 快照只在 `idle → active` 时取一次，之后按 Tab 不重新枚举，列表不会在眼前跳动。
final class SwitcherController: NSObject {

    /// 默认延迟显出阈值：覆盖人手快速敲击 `Option+Tab` 并释放的盲切窗口，消除面板闪屏。
    static let panelShowDelay: DispatchTimeInterval = .milliseconds(120)

    /// 面板展示周期的纯逻辑状态机（无 AppKit 依赖，便于直接做确定性回归测试）。
    struct Presentation {
        enum Phase: Equatable {
            case idle
            case pending(windowCount: Int)
            case visible(windowCount: Int)
        }

        enum Effect: Equatable {
            case none
            case scheduleReveal
            case revealNow
            case updateSelection
            case confirm(index: Int?)
            case cancel
        }

        private(set) var phase: Phase = .idle
        private(set) var selectedIndex = 0

        /// 会话是否处于活跃期（含待显期与已上屏期，输入层在此期间需拦截导航键与松开事件）。
        var isActive: Bool {
            if case .idle = phase { return false }
            return true
        }

        /// 面板是否已经实例化上屏。
        var isPanelVisible: Bool {
            if case .visible = phase { return true }
            return false
        }

        var windowCount: Int {
            switch phase {
            case .idle: return 0
            case .pending(let count), .visible(let count): return count
            }
        }

        mutating func begin(windowCount: Int, forward: Bool, delayed: Bool) -> Effect {
            guard windowCount > 1 else { return .none }
            selectedIndex = forward ? min(1, windowCount - 1) : windowCount - 1
            if delayed {
                phase = .pending(windowCount: windowCount)
                return .scheduleReveal
            }
            phase = .visible(windowCount: windowCount)
            return .revealNow
        }

        mutating func revealTimerFired() -> Effect {
            guard case .pending(let count) = phase else { return .none }
            phase = .visible(windowCount: count)
            return .revealNow
        }

        mutating func step(_ delta: Int) -> Effect {
            switch phase {
            case .idle:
                return .none
            case .pending(let count):
                selectedIndex = (selectedIndex + delta + count) % count
                phase = .visible(windowCount: count)
                return .revealNow
            case .visible(let count):
                selectedIndex = (selectedIndex + delta + count) % count
                return .updateSelection
            }
        }

        mutating func select(index: Int) -> Effect {
            switch phase {
            case .idle:
                return .none
            case .pending(let count):
                selectedIndex = min(max(index, 0), count - 1)
                phase = .visible(windowCount: count)
                return .revealNow
            case .visible(let count):
                selectedIndex = min(max(index, 0), count - 1)
                return .updateSelection
            }
        }

        /// 跨行移动前需确保面板已排版；若刚从待显期转为可见则返回 `true` 由外部先构建网格。
        mutating func promoteToVisibleIfPending() -> Bool {
            guard case .pending(let count) = phase else { return false }
            phase = .visible(windowCount: count)
            return true
        }

        mutating func updateSelectedIndex(_ index: Int) {
            guard isActive, (0..<windowCount).contains(index) else { return }
            selectedIndex = index
        }

        /// 松开修饰键可能同时来自 event tap 和 watchdog，切回 `.idle` 保证只确认一次。
        mutating func confirm() -> Effect {
            guard isActive else { return .none }
            let count = windowCount
            let target = (0..<count).contains(selectedIndex) ? selectedIndex : nil
            phase = .idle
            selectedIndex = 0
            return .confirm(index: target)
        }

        mutating func cancel() -> Effect {
            guard isActive else { return .none }
            phase = .idle
            selectedIndex = 0
            return .cancel
        }
    }

    private let input = InputCoordinator()
    private let watchdog = ModifierWatchdog()
    private let dockPreview = DockHoverPreviewController()
    private let session = SwitcherSession.shared

    private var presentation = Presentation()
    private var pendingWindows: [SwitcherSession.Card] = []
    private var revealWorkItem: DispatchWorkItem?

    private var panel: SwitcherPanel?
    private var grid: WindowGridView?
    private var scrollView: NSScrollView?
    private var cards: [WindowCardView] = []

    /// 单行最多铺多宽（超出则换行），以及最多显示几行（超出则滚动）
    private let maxVisibleRows = 4

    // MARK: - 启动

    func start() {
        input.isPanelVisible = { [weak self] in self?.presentation.isActive ?? false }
        input.onEvent = { [weak self] event in self?.handle(event) }
        input.onUserKeyActivity = { [weak self] in self?.dockPreview.dismissIfActive() }
        input.onModeChange = { [weak self] _ in self?.cancel() }
        input.start()

        dockPreview.isSuppressedBySwitcher = { [weak self] in self?.presentation.isActive ?? false }
        dockPreview.start()

        watchdog.onReleased = { [weak self] in self?.confirm() }

        // 切 Space 时面板必须撤掉，否则会残留在旧空间。这里绝不能重新激活呼出前的 app：
        // Space 切换正是用户主动离开它的信号。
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
            if presentation.isActive {
                apply(presentation.step(forward ? 1 : -1))
            } else {
                show(forward: forward, hold: .maskAlternate)
            }

        case .navigate(let key):
            guard presentation.isActive else { return }
            switch key {
            case .previous:      apply(presentation.step(-1))
            case .next:          apply(presentation.step(1))
            case .rowUp:         moveRow(-1)
            case .rowDown:       moveRow(1)
            case .escape:        cancel()
            case .confirm:       confirm()
            case .digit(let n):  apply(presentation.select(index: n))
            }

        case .holdReleased:
            confirm()

        case .abort:
            cancel()
        }
    }

    /// 菜单栏「显示切换器」与调试入口。
    ///
    /// 注意 hold 传空且立即显示：这条路径下用户没有按住 Option，直接上屏而不延迟；
    /// 若已经在待显期则立即把面板显出来。
    func showFromMenu() {
        if presentation.isActive {
            apply(presentation.revealTimerFired())
            return
        }
        show(forward: true, hold: [])
    }

    // MARK: - 状态副作用应用

    private func apply(_ effect: Presentation.Effect) {
        switch effect {
        case .none:
            break
        case .scheduleReveal:
            schedulePanelReveal()
        case .revealNow:
            revealPendingPanelNow()
        case .updateSelection:
            updateSelection()
        case .confirm(let targetIndex):
            hidePanel()
            session.finish(selecting: targetIndex)
        case .cancel:
            hidePanel()
            session.finish(selecting: nil)
        }
    }

    private func schedulePanelReveal() {
        revealWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.apply(self.presentation.revealTimerFired())
        }
        revealWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.panelShowDelay, execute: item)
    }

    private func revealPendingPanelNow() {
        revealWorkItem?.cancel()
        revealWorkItem = nil
        guard panel == nil, !pendingWindows.isEmpty else {
            updateSelection()
            return
        }
        let windows = pendingWindows
        pendingWindows = []
        buildPanel(windows: windows)
        updateSelection()
    }

    // MARK: - 导航

    /// 上下键在行之间移动：取当前卡片的水平中心，在目标行里选水平位置最接近的一张。
    /// 卡片宽度不一，所以不能按列号平移。若仍在待显期则立即构建网格后再换行。
    private func moveRow(_ delta: Int) {
        guard presentation.isActive else { return }
        if presentation.promoteToVisibleIfPending() {
            revealPendingPanelNow()
        }
        guard let grid, !cards.isEmpty, grid.rowCount() > 1 else { return }
        let current = presentation.selectedIndex
        guard cards.indices.contains(current),
              let row = grid.rowIndex(ofCard: current) else { return }
        let centerX = cards[current].frame.midX
        let targetRow = (row + delta + grid.rowCount()) % grid.rowCount()
        guard let target = grid.card(inRow: targetRow, nearestTo: centerX) else { return }
        presentation.updateSelectedIndex(target)
        updateSelection()
    }

    private func updateSelection() {
        let selected = presentation.selectedIndex
        for (i, card) in cards.enumerated() { card.setHighlighted(i == selected) }
        guard cards.indices.contains(selected) else { return }
        // 选中项滚出视野时自动滚入
        cards[selected].scrollToVisible(cards[selected].bounds.insetBy(dx: -12, dy: -12))
    }

    // MARK: - 确认 / 取消

    private func confirm() {
        apply(presentation.confirm())
    }

    private func cancel() {
        apply(presentation.cancel())
    }

    // MARK: - 呼出

    private func show(forward: Bool, hold: CGEventFlags) {
        dockPreview.dismissIfActive()
        let start = session.begin()
        guard case let .ready(windows) = start else {
            // 权限还没到位，引导用户
            if case .unavailable = start { OnboardingWindowController.shared.show() }
            return
        }

        pendingWindows = windows
        // 仅在按住修饰键呼出且无需抢 keyWindow（CGEventTap 主路径）时启用延迟显出；
        // 菜单呼出或 Carbon 降级模式（面板需立即 makeKey 才能收导航键）直接上屏。
        let shouldDelay = !hold.isEmpty && !input.panelNeedsKeyWindow
        apply(presentation.begin(windowCount: windows.count, forward: forward, delayed: shouldDelay))

        // 只有「按住修饰键呼出」的路径才需要松开确认的兜底轮询；
        // 菜单呼出时 hold 为空，靠 Esc / Return / 点击结束
        if !hold.isEmpty { watchdog.start(hold: hold) }
    }

    // MARK: - 面板构建

    private func buildPanel(windows: [SwitcherSession.Card]) {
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

        let root = RoundedVisualEffectView(frame: NSRect(x: 0, y: 0,
                                                         width: innerWidth + pad * 2,
                                                         height: innerHeight + pad * 2),
                                           cornerRadius: 20)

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
            context.duration = 0.09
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
        revealWorkItem?.cancel()
        revealWorkItem = nil
        pendingWindows = []
        watchdog.stop()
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
        guard presentation.isPanelVisible else { return }
        cancel()
    }
}
