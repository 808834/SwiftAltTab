import CoreGraphics
import Foundation

/// CGWindowList 在重构后的**唯一**职责：回答「哪些窗口此刻在当前 Space 上屏」以及它们的 level。
///
/// 窗口的存在性、标题、最小化状态一律以 AX 为准（见 `AppRecord`）；
/// CGWindowList 只用来区分「在当前 Space」与「在其他 Space」，因为 AX 拿不到这个信息。
enum SpaceProbe {

    struct Result {
        /// 当前 Space 上屏的窗口 ID（`.optionOnScreenOnly` 只返回当前 Space）
        let onScreenIDs: Set<CGWindowID>
        /// windowID → CGWindow level。普通文档窗口是 0，工具面板通常 > 0。
        let levels: [CGWindowID: Int]
        /// 前到后的 z-order 排名，用于冷启动时近似 MRU
        let zOrder: [CGWindowID: Int]
    }

    static func probe() -> Result {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return Result(onScreenIDs: [], levels: [:], zOrder: [:])
        }
        var ids = Set<CGWindowID>()
        var levels: [CGWindowID: Int] = [:]
        var zOrder: [CGWindowID: Int] = [:]
        for (rank, info) in raw.enumerated() {
            guard let num = info[kCGWindowNumber as String] as? NSNumber else { continue }
            let wid = CGWindowID(num.uint32Value)
            ids.insert(wid)
            levels[wid] = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            zOrder[wid] = rank
        }
        return Result(onScreenIDs: ids, levels: levels, zOrder: zOrder)
    }

    /// 跨 Space 的窗口存在性：每个 pid 名下「像是真实窗口」的 CGWindowID
    ///（layer 0、不透明、尺寸不小于 `WindowFilter.minSize`、**归属于某个 Space**）。
    /// 最后一条靠私有 API `CGSCopySpacesForWindows`：`.optionAll` 连 orderOut 的隐形窗口也列，
    /// 不过滤的话暴力枚举会把 WeChat 的隐藏窗之类翻出来当成真窗口。
    ///
    /// 这是为了补 AX 的一个盲区 —— `kAXWindows` **只返回当前 Space 上的窗口和最小化窗口**，
    /// 其他 Space（含全屏 Space）上的窗口被静默省略，而且返回的是「成功、空列表」而非错误
    ///（2026-08 两侧实测：在桌面时 IINA 的全屏窗 AX=0 / CG 可见；切进 IINA 的全屏 Space 后
    /// 反过来 Orca / IDEA 的 AX 列表为空）。两个用途：
    /// 1. 对账时窗口不在 AX 列表里但仍在这里 → 它只是在别的 Space，不算缺席；
    /// 2. 这里有、AX 没列、模型也不认识的 wid → 交给暴力枚举把它的 AX 元素找出来。
    static func liveWindowIDs() -> [pid_t: Set<CGWindowID>] {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }
        var result: [pid_t: Set<CGWindowID>] = [:]
        for info in raw {
            guard let num = info[kCGWindowNumber as String] as? NSNumber,
                  let owner = info[kCGWindowOwnerPID as String] as? NSNumber,
                  ((info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0) == 0,
                  ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  (bounds["Width"] ?? 0) >= WindowFilter.minSize.width,
                  (bounds["Height"] ?? 0) >= WindowFilter.minSize.height
            else { continue }
            let wid = CGWindowID(num.uint32Value)
            // 上屏的必然在当前 Space，省一次 IPC；不上屏的要确认它在**某个** Space 上
            let onScreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            guard onScreen || cgsWindowBelongsToAnySpace(wid) else { continue }
            result[pid_t(owner.int32Value), default: []].insert(wid)
        }
        return result
    }
}
