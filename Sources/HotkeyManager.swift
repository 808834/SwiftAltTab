import AppKit
import Carbon.HIToolbox

/// Carbon 降级路径：没有辅助功能权限时使用。
///
/// `RegisterEventHotKey` 不需要任何 TCC 权限，所以在权限缺失时仍能呼出面板；
/// 代价是面板必须成为 key window 才能收到导航键，且拿不到「松开 Option」事件
/// （那部分交给 `ModifierWatchdog` 的免权限轮询兜底）。
final class CarbonHotkeyEngine: HotkeyEngine {
    var onEvent: ((HotkeyEvent) -> Void)?
    var onUserKeyActivity: (() -> Void)?
    var isPanelVisible: () -> Bool = { false }
    var bindings: [HotkeyAction: HotkeyBinding] = HotkeyBinding.defaults

    var requiresKeyWindow: Bool { true }

    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var eventHandler: EventHandlerRef?
    private var keyMonitor: Any?
    /// hotKeyID.id → 动作
    private var actionsByID: [UInt32: HotkeyAction] = [:]

    @discardableResult
    func start() -> Bool {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))

        let handler: EventHandlerUPP = { _, event, userData in
            guard let userData, let event else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event,
                                           EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr else { return status }
            let engine = Unmanaged<CarbonHotkeyEngine>.fromOpaque(userData).takeUnretainedValue()
            engine.hotKeyFired(id: hotKeyID.id)
            return noErr
        }

        let install = InstallEventHandler(GetEventDispatcherTarget(), handler, 1, &spec,
                                          Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        guard install == noErr else {
            NSLog("SwiftAltTab: Carbon 事件处理器安装失败 (%d)", install)
            return false
        }

        var registered = false
        var nextID: UInt32 = 1
        for (action, binding) in bindings {
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: 0x53544131, id: nextID)
            let status = RegisterEventHotKey(UInt32(binding.keyCode), binding.carbonModifiers,
                                             hotKeyID, GetEventDispatcherTarget(), 0, &ref)
            if status == noErr {
                actionsByID[nextID] = action
                hotKeyRefs.append(ref)
                registered = true
            } else {
                NSLog("SwiftAltTab: 热键注册失败 (%d)，可能被其他程序占用（例如 AltTab）", status)
            }
            nextID += 1
        }
        guard registered else { stop(); return false }

        installKeyMonitor()
        return true
    }

    func stop() {
        for ref in hotKeyRefs { if let ref { UnregisterEventHotKey(ref) } }
        hotKeyRefs.removeAll()
        actionsByID.removeAll()
        if let eventHandler { RemoveEventHandler(eventHandler) }
        eventHandler = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    deinit { stop() }

    private func hotKeyFired(id: UInt32) {
        guard ActiveConsoleSession.belongsToCurrentUser() else { return }
        guard let action = actionsByID[id] else { return }
        // 面板已打开时，Tab 由下面的 local monitor 处理。
        // 不加这个守卫，Carbon 回调与 local monitor 会双触发，导致 Tab 一次跳两格。
        guard !isPanelVisible() else { return }
        onEvent?(.trigger(action))
    }

    /// 面板成为 key window 后的导航键。只在降级模式安装。
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isPanelVisible() else { return event }
            guard ActiveConsoleSession.belongsToCurrentUser() else { return event }
            let keyCode = Int64(event.keyCode)

            // 面板打开时的 Tab 由这里处理（Carbon 回调已被守卫挡住）
            if let binding = self.bindings[.cycleForward], keyCode == Int64(binding.keyCode) {
                let backward = event.modifierFlags.contains(.shift)
                self.onEvent?(.trigger(backward ? .cycleBackward : .cycleForward))
                return nil
            }
            if let nav = NavKey.from(keyCode: keyCode) {
                self.onEvent?(.navigate(nav))
                return nil
            }
            return event
        }
    }
}
