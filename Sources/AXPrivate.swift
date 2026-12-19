import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - 私有 API 绑定

/// `_AXUIElementGetWindow` 是 HIServices 导出的私有符号，用于把 AX 窗口元素映射到 CGWindowID。
/// 这是唯一能把「可精确操控的 AX 世界」与「可截图的 CGWindow 世界」对应起来的途径
/// （开源项目 AltTab 用的也是它）。
///
/// 本项目是纯 swiftc 多文件编译、没有桥接头文件，因此用 @_silgen_name 直接绑定符号；
/// 链接期由 ApplicationServices 解析。若未来系统移除该符号，会在**链接期**报错而非运行期崩溃。
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement,
                                   _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

/// `_AXUIElementCreateWithRemoteToken`：用「远程 token」直接构造某 app 的 AX 元素，不经过任何枚举。
/// token 布局 20 字节：pid(Int32) + 0(Int32) + 'coco'(0x636f636f) + 元素 ID(UInt64)。
/// 元素 ID 是 app 内部的自增序号，所以可以从 0 开始暴力试探，role == AXWindow 的就是窗口。
/// 这是绕过「`kAXWindows` 不返回其他 Space 上的窗口」的唯一办法（AltTab 同款）。
@_silgen_name("_AXUIElementCreateWithRemoteToken")
private func _AXUIElementCreateWithRemoteToken(_ token: CFData) -> Unmanaged<AXUIElement>?

/// SDK 里没有导出这个常量，只能用字符串字面量
let kAXFullScreenAttributeName = "AXFullScreen"

// MARK: - AXUIElement 便捷扩展

extension AXUIElement {

    /// AX 窗口元素 → CGWindowID。少数窗口取不到，返回 nil（此时降级为图标占位）。
    var cgWindowID: CGWindowID? {
        var wid = CGWindowID(0)
        guard _AXUIElementGetWindow(self, &wid) == .success, wid != 0 else { return nil }
        return wid
    }

    var processID: pid_t? {
        var p: pid_t = 0
        guard AXUIElementGetPid(self, &p) == .success else { return nil }
        return p
    }

    /// 设置消息超时（秒）。在 **app 元素**上设置会作用于该 app 的所有子元素。
    ///
    /// 系统默认 6 秒。实测对无响应的 app（例如后台忙碌的 Lightroom Classic）发 AX 查询
    /// 会阻塞调用线程超过 2 分钟，因此这是必需项而非优化项。
    func setMessagingTimeout(_ seconds: Float) {
        AXUIElementSetMessagingTimeout(self, seconds)
    }

    // MARK: 属性读取
    //
    // 全部是**同步 mach IPC**，对无响应 app 会阻塞到 messaging timeout。
    // 只能在 AXWorker 的后台队列上调用，绝不在主线程调用。

    private func copyRaw(_ name: String) -> CFTypeRef? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &raw) == .success else { return nil }
        return raw
    }

    func stringAttribute(_ name: String) -> String? {
        guard let raw = copyRaw(name), CFGetTypeID(raw) == CFStringGetTypeID() else { return nil }
        return (raw as! CFString) as String
    }

    var axURL: URL? { copyRaw(kAXURLAttribute) as? URL }

    func boolAttribute(_ name: String) -> Bool? {
        guard let raw = copyRaw(name) else { return nil }
        if CFGetTypeID(raw) == CFBooleanGetTypeID() { return CFBooleanGetValue((raw as! CFBoolean)) }
        return (raw as? NSNumber)?.boolValue
    }

    /// 子元素（例如 kAXFocusedWindowAttribute）。
    /// 必须用 CFGetTypeID 校验 —— `as? AXUIElement` 在 CF 类型间不做真实检查。
    func elementAttribute(_ name: String) -> AXUIElement? {
        guard let raw = copyRaw(name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    /// 窗口 frame（AX 坐标系：原点在主屏左上角，Y 向下）
    func rectAttribute() -> CGRect? {
        guard let posRaw = copyRaw(kAXPositionAttribute), CFGetTypeID(posRaw) == AXValueGetTypeID(),
              let sizeRaw = copyRaw(kAXSizeAttribute), CFGetTypeID(sizeRaw) == AXValueGetTypeID()
        else { return nil }
        var p = CGPoint.zero
        var s = CGSize.zero
        AXValueGetValue((posRaw as! AXValue), .cgPoint, &p)
        AXValueGetValue((sizeRaw as! AXValue), .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    /// 枚举窗口。先取真实数量再按 range 拷贝，避免窗口极多的 app 一次性拷贝造成长时间阻塞。
    ///
    /// **返回 nil 表示读取失败**（AX 超时、应用无响应、进程正在退出），
    /// 返回空数组才表示「这个应用确实没有窗口」。
    /// 两者必须区分：把读取失败当成「没有窗口」会导致调用方误删该应用的全部窗口，
    /// 下一轮读取成功时再重新加回来 —— 表现为窗口莫名其妙跑到列表最末尾。
    func axWindows(limit: CFIndex = 128) -> [AXUIElement]? {
        var count: CFIndex = 0
        let countResult = AXUIElementGetAttributeValueCount(self, kAXWindowsAttribute as CFString, &count)
        guard countResult == .success else { return nil }   // 读不到数量 = 失败
        guard count > 0 else { return [] }                  // 数量为 0 = 确实没窗口

        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(self, kAXWindowsAttribute as CFString,
                                             0, min(count, limit), &raw) == .success,
              let array = raw as? [AnyObject] else { return nil }
        return array.compactMap { obj in
            CFGetTypeID(obj) == AXUIElementGetTypeID() ? (obj as! AXUIElement) : nil
        }
    }

    /// 暴力枚举某 app 的全部 AX 窗口元素（不分 Space）。**只在 AXWorker 队列上调用。**
    ///
    /// 返回 nil 表示 app 无响应（连续超时），调用方不要把它当成「没有窗口」。
    /// 实测 macOS 15.6：原生 / Electron / JVM 应用都可用，2000 个 ID 约 0.03–0.09s；
    /// 元素 ID 随 app 创建过的元素数增长（IDEA 跑久了窗口 ID 能到 900+），所以上限给得宽。
    ///
    /// **注意**：个别应用（实测 WeChat）由此拿到的元素与 `kAXWindows` 列出的元素**不相等**，
    /// 却指向同一个 CGWindowID。调用方必须按 CGWindowID 去重，不能只靠元素相等性。
    static func windowsByBruteForce(pid: pid_t, limit: UInt64 = 8192) -> [AXUIElement]? {
        var token = Data(count: 20)
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: Int32(pid)) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: Int32(0x636f636f)) { Data($0) })
        var found: [AXUIElement] = []
        var timeouts = 0
        for id in UInt64(0)..<limit {
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: id) { Data($0) })
            guard let element = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue()
            else { continue }
            element.setMessagingTimeout(0.25)   // 新造的元素不继承 app 元素的超时
            var raw: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &raw) {
            case .success:
                timeouts = 0
                if let role = raw as? String, role == kAXWindowRole { found.append(element) }
            case .cannotComplete:
                timeouts += 1
                if timeouts >= 3 { return nil }   // app 无响应，别在这儿耗 8192 次超时
            default:
                continue   // 无效 ID（.invalidUIElement）是常态，快速跳过
            }
        }
        return found
    }

    // MARK: 属性写入 / 动作

    @discardableResult
    func perform(_ action: String) -> Bool {
        AXUIElementPerformAction(self, action as CFString) == .success
    }

    @discardableResult
    func setAttribute(_ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(self, name as CFString, value) == .success
    }

    @discardableResult
    func setAttribute(_ name: String, _ value: Bool) -> Bool {
        setAttribute(name, value ? kCFBooleanTrue : kCFBooleanFalse)
    }
}
