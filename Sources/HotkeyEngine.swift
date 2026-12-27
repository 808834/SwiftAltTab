import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// 热键触发的动作
enum HotkeyAction: CaseIterable {
    case cycleForward       // Option+Tab
    case cycleBackward      // Option+Shift+Tab
}

/// 面板可见时接管的导航键
enum NavKey {
    /// 左右方向：在 MRU 序列上前后移动
    case previous, next
    /// 上下方向：在网格的行之间移动
    case rowUp, rowDown
    case escape, confirm
    case digit(Int)
}

/// 输入层给状态机的语义化事件
enum HotkeyEvent {
    case trigger(HotkeyAction)
    case navigate(NavKey)
    /// 持有修饰键（Option）松开 → 确认切换
    case holdReleased
    /// 异常态（tap 掉线、切 Space 等）→ 取消
    case abort
}

/// 一条热键绑定。
///
/// `hold` 与 `extra` **必须分开**：「松开确认」只看 hold 位，
/// 否则用户在面板打开期间按 Shift 换方向会被误判成松开确认。
struct HotkeyBinding {
    var keyCode: UInt16
    /// 必须按住不放的修饰键，松开即确认（Windows Alt+Tab 手感的核心）
    var hold: CGEventFlags
    /// 附加修饰键，按下与否只影响方向，不影响确认
    var extra: CGEventFlags

    /// 只比较设备无关的四个修饰位，忽略左右键位与 numpad / Caps Lock 等噪声位
    static let significant: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]

    func matches(keyCode code: Int64, flags: CGEventFlags) -> Bool {
        guard code == Int64(keyCode) else { return false }
        return flags.intersection(Self.significant)
            == hold.union(extra).intersection(Self.significant)
    }

    static let cycleForward = HotkeyBinding(keyCode: UInt16(kVK_Tab),
                                            hold: .maskAlternate, extra: [])
    static let cycleBackward = HotkeyBinding(keyCode: UInt16(kVK_Tab),
                                             hold: .maskAlternate, extra: .maskShift)

    static let defaults: [HotkeyAction: HotkeyBinding] = [
        .cycleForward: .cycleForward,
        .cycleBackward: .cycleBackward,
    ]

    /// 转换为 Carbon 的修饰键掩码（降级路径用）
    var carbonModifiers: UInt32 {
        let combined = hold.union(extra)
        var mask: UInt32 = 0
        if combined.contains(.maskAlternate) { mask |= UInt32(optionKey) }
        if combined.contains(.maskShift)     { mask |= UInt32(shiftKey) }
        if combined.contains(.maskCommand)   { mask |= UInt32(cmdKey) }
        if combined.contains(.maskControl)   { mask |= UInt32(controlKey) }
        return mask
    }
}

/// 输入引擎抽象：CGEventTap 主路径 / Carbon 降级路径
protocol HotkeyEngine: AnyObject {
    var onEvent: ((HotkeyEvent) -> Void)? { get set }
    var onUserKeyActivity: (() -> Void)? { get set }
    var isPanelVisible: () -> Bool { get set }
    var bindings: [HotkeyAction: HotkeyBinding] { get set }

    /// 降级路径需要面板成为 key window 才能收到键盘事件；tap 路径不需要
    var requiresKeyWindow: Bool { get }

    @discardableResult func start() -> Bool
    func stop()
}

extension NavKey {
    /// 面板可见时接管的按键。两条路径共用同一张映射表。
    static func from(keyCode: Int64) -> NavKey? {
        switch keyCode {
        case 53:            return .escape                  // Esc
        case 36, 76:        return .confirm                 // Return / 小键盘 Enter
        case 123:           return .previous                // ←
        case 124:           return .next                    // →
        case 126:           return .rowUp                   // ↑ 上一行
        case 125:           return .rowDown                 // ↓ 下一行
        case 51:            return .previous                // Delete
        case 18...26:       return .digit(Int(keyCode) - 18) // 1-9
        case 29:            return .digit(9)                 // 0 → 第 10 个
        default:            return nil
        }
    }
}
