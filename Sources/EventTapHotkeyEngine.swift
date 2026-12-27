import AppKit
import CoreGraphics

/// CGEventTap 主路径。
///
/// 相比原来的 Carbon 热键 + NSEvent monitor 组合，它一次性解决三个问题：
/// - **松开 Option 检测不到**：tap 直接看到 flagsChanged，不依赖 NSEvent 的 global monitor
/// - **Tab 跳两格**：唯一事件源，不会出现 Carbon 回调与 local monitor 双触发
/// - **Tab 漏进前台 app**：`.defaultTap` 可以吞掉事件，vim 之类不会收到多余的 Tab
final class EventTapHotkeyEngine: HotkeyEngine {
    var onEvent: ((HotkeyEvent) -> Void)?
    var onUserKeyActivity: (() -> Void)?
    var isPanelVisible: () -> Bool = { false }
    var bindings: [HotkeyAction: HotkeyBinding] = HotkeyBinding.defaults

    var requiresKeyWindow: Bool { false }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var healthTimer: Timer?
    private let dockClick = DockClickMinimizer()
    static let keyboardMask = [CGEventType.keyDown, .keyUp, .flagsChanged]
        .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    /// 本次会话正在「持有」的修饰键（通常是 Option）
    private var activeHold: CGEventFlags = []
    /// 防止用户切换后每个事件都重复触发取消
    private var wasActiveConsoleUser = true

    /// tap 彻底不可用时通知上层降级
    var onFailure: (() -> Void)?

    // MARK: - 生命周期

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        // 没有辅助功能权限时 tapCreate 会静默失败，先判断可以少走一趟
        guard Permissions.accessibilityGranted else { return false }

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,        // 会话级：看得到所有 app 的键盘事件
            place: .headInsertEventTap,     // 插到最前
            options: .defaultTap,           // 非 listenOnly —— 可以吞掉 Option+Tab
            eventsOfInterest: Self.keyboardMask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        // commonModes：菜单弹出 / 窗口拖拽 tracking 期间也要能收事件
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)

        tap = port
        source = runLoopSource
        dockClick.start()
        startHealthTimer()
        return true
    }

    func stop() {
        dockClick.stop()
        healthTimer?.invalidate(); healthTimer = nil
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        source = nil
        tap = nil
        activeHold = []
        wasActiveConsoleUser = true
    }

    deinit { stop() }

    /// tap 可能被系统「静默」禁用（主线程卡顿超过 1 秒等），每 2 秒体检一次
    private func startHealthTimer() {
        healthTimer?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, let tap = self.tap else { return }
            guard !CGEvent.tapIsEnabled(tap: tap) else { return }
            NSLog("SwiftAltTab: event tap 被禁用，尝试重新启用")
            CGEvent.tapEnable(tap: tap, enable: true)
            if !CGEvent.tapIsEnabled(tap: tap) {
                NSLog("SwiftAltTab: event tap 无法恢复（权限被撤销？），降级")
                self.onEvent?(.abort)
                self.stop()
                self.onFailure?()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
    }

    // MARK: - 事件分发
    //
    // 跑在主 run loop 上，必须极快：单次回调超过 1 秒系统就会禁用这个 tap。

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // 被超时 / 用户输入打断而禁用 —— 这两个 type 不在 mask 里也会送达
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            dockClick.cancel()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            NSLog("SwiftAltTab: event tap 被禁用 (type=\(type.rawValue))，已重新启用")
            return nil
        }

        if type == .keyDown || type == .flagsChanged { dockClick.cancel() }
        if type == .keyDown { onUserKeyActivity?() }
        let flags = event.flags
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let visible = isPanelVisible()
        // 普通输入直接放行，不在每次按键时同步查询控制台。
        if !visible && activeHold.isEmpty &&
            (type != .keyDown || !bindings.values.contains(where: { $0.matches(keyCode: keyCode, flags: flags) })) {
            return Unmanaged.passUnretained(event)
        }

        // CGEventTap 是 session 级别的；快速用户切换时，其他用户的实例
        // 也可能收到同一份键盘事件。非当前 console 用户只旁路事件，绝不
        // 打开面板、确认切换或吞掉前台应用的键盘输入。
        guard ActiveConsoleSession.belongsToCurrentUser() else {
            activeHold = []
            if visible && wasActiveConsoleUser {
                onEvent?(.abort)
            }
            wasActiveConsoleUser = false
            return Unmanaged.passUnretained(event)
        }
        wasActiveConsoleUser = true

        switch type {
        case .flagsChanged:
            // 持有键松开。面板已关掉时（Esc 取消等）也要清掉 activeHold，
            // 否则它会一直残留，让后续无关的 keyUp 被误吞。
            if !activeHold.isEmpty, flags.intersection(activeHold).isEmpty {
                activeHold = []
                if visible {
                    onEvent?(.holdReleased)
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)

        case .keyDown:
            for (action, binding) in bindings where binding.matches(keyCode: keyCode, flags: flags) {
                activeHold = binding.hold.intersection(HotkeyBinding.significant)
                onEvent?(.trigger(action))
                return nil     // 吞掉：前台 app 收不到 Option+Tab
            }
            if visible, let nav = NavKey.from(keyCode: keyCode) {
                onEvent?(.navigate(nav))
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .keyUp:
            // 与被吞掉的 keyDown 配对的 keyUp 也要吞掉，避免前台 app 收到不成对的事件
            if bindings.values.contains(where: { $0.keyCode == UInt16(keyCode) }),
               visible || !activeHold.isEmpty {
                return nil
            }
            if visible, NavKey.from(keyCode: keyCode) != nil { return nil }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }
}

/// C 回调必须是全局函数或不捕获上下文的闭包
private let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let engine = Unmanaged<EventTapHotkeyEngine>.fromOpaque(userInfo).takeUnretainedValue()
    return engine.handle(type: type, event: event)
}
