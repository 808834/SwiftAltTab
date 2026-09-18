import CoreGraphics

// MARK: - SkyLight (CoreGraphics Services) 私有 API
//
// 用途：抓取**最小化 / 在其他 Space** 的窗口内容。
// `CGWindowListCreateImage` 对这类窗口只会返回 nil —— 它只能抓当前 Space 上屏的窗口，
// 这就是为什么最小化的窗口在切换器里只能显示应用图标占位。
// `CGSHWCaptureWindowList` 走的是窗口服务器保留的后备存储，理论上不受上屏状态限制
// （开源项目 AltTab 长期用的就是它）。

typealias CGSConnectionID = UInt32

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSHWCaptureWindowList")
func CGSHWCaptureWindowList(_ connection: CGSConnectionID,
                            _ windowList: UnsafeMutablePointer<CGWindowID>,
                            _ windowCount: UInt32,
                            _ options: UInt32) -> Unmanaged<CFArray>?

/// `CGSCopySpacesForWindows`：窗口归属的 Space ID 列表（mask 7 = 所有 Space）。
/// 传多个窗口返回的是并集，所以按窗口逐个查。
@_silgen_name("CGSCopySpacesForWindows")
func CGSCopySpacesForWindows(_ connection: CGSConnectionID,
                             _ mask: Int32,
                             _ windowIDs: CFArray) -> Unmanaged<CFArray>?

/// WindowServer 对窗口 Space 归属的回答。
///
/// `CGSCopySpacesForWindows` 是私有 API，也会暂时拿不到结果。不能把这种「不知道」
/// 降格为「明确不属于任何 Space」，否则一次 WindowServer 抖动就会触发窗口删除。
enum CGSSpaceMembership {
    case belongsToSpace
    case noSpace
    case unknown
}

/// 窗口是否归属于**任何一个** Space。
///
/// 这是区分「在别的 Space 上」与「根本不在任何 Space 上（orderOut 的隐形窗口）」的唯一办法：
/// `CGWindowListCopyWindowInfo(.optionAll)` 两种都会列出，`kAXWindows` 两种都不列。
/// 实测：真实窗口（含最小化的）都归属某个 Space（桌面 = 1，全屏 Space 是大号 ID），
/// 而 WeChat 的隐藏窗、IINA 关掉的对话框、各种 500×500 辅助窗一律是空数组。
func cgsWindowSpaceMembership(_ windowID: CGWindowID) -> CGSSpaceMembership {
    guard let raw = CGSCopySpacesForWindows(CGSMainConnectionID(), 7, [windowID] as CFArray) else {
        return .unknown
    }
    return CFArrayGetCount(raw.takeRetainedValue()) > 0 ? .belongsToSpace : .noSpace
}

enum CGSCaptureOption {
    /// 按名义分辨率抓取（不带 Retina 缩放，省内存）
    static let nominalResolution: UInt32 = 0x0200
    /// 忽略全局裁剪 —— 抓取不在屏幕上的窗口时必须带上
    static let ignoreGlobalClip: UInt32 = 0x0800
}

/// 用窗口服务器的后备存储抓取窗口，可用于最小化 / 其他 Space 的窗口。
///
/// 本机实测（macOS 15.7.7，20 个窗口）：
/// `CGWindowListCreateImage` 只抓到 8 个（全是当前可见的），
/// 本函数抓到 20 个，包括全部最小化窗口。
func cgsCaptureWindow(_ windowID: CGWindowID) -> CGImage? {
    var list = [windowID]
    let options = CGSCaptureOption.nominalResolution | CGSCaptureOption.ignoreGlobalClip
    guard let raw = CGSHWCaptureWindowList(CGSMainConnectionID(), &list, 1, options) else { return nil }
    guard let images = raw.takeRetainedValue() as? [CGImage], let image = images.first else { return nil }
    guard image.width > 1, image.height > 1, !image.isBlank else { return nil }
    return image
}

extension CGImage {
    /// 是否为纯色空白。抓到一张全白/全黑的图和抓不到一样没用，
    /// 判定为空白时宁可退回应用图标占位。
    var isBlank: Bool {
        guard let data = dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return true }
        let length = CFDataGetLength(data)
        guard length > 0 else { return true }
        let step = max(1, length / 4000)   // 最多采样 4000 个字节，成本可忽略
        let first = ptr[0]
        var i = 0
        while i < length {
            if ptr[i] != first { return false }
            i += step
        }
        return true
    }
}
