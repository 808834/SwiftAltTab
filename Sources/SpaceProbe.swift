import CoreGraphics
import Foundation

/// WindowServer 的物理窗口快照。
///
/// `CGWindowList*` / `CGS*` 都可能同步等待 WindowServer，绝不能把它们放在主线程或 event tap
/// 回调里。`cached()` 立即返回上一次完整结果，`refresh()` 在专用串行队列更新它。
/// 多个调用者合并为一次读取，避免一次切换同时发起 N 轮全窗口扫描。
enum SpaceProbe {

    struct Result {
        let onScreenIDs: Set<CGWindowID>
        let levels: [CGWindowID: Int]
        let zOrder: [CGWindowID: Int]

        static let empty = Result(onScreenIDs: [], levels: [:], zOrder: [:])
    }

    struct Snapshot {
        let result: Result
        let liveWindowIDs: [pid_t: Set<CGWindowID>]
        /// 被 CGS 明确确认在某个 Space 内的窗口之外，无法判定存活状态的窗口。
        /// 对账层必须把它们当作“暂不删除”，而不是“已消失”。
        let unknownWindowIDs: [pid_t: Set<CGWindowID>]
        /// `false` 表示 `.optionAll` 本身读取失败；本轮不能根据缺席删除任何窗口。
        let livenessComplete: Bool
    }

    private static let queue = DispatchQueue(label: "com.swiftalttab.windowserver",
                                             qos: .userInitiated)
    private static let lock = NSLock()
    private static var latest = Result.empty
    private static var refreshInFlight = false
    private static var waiters: [(Snapshot) -> Void] = []

    /// 主线程可安全读取的最近一次完整快照；从不发 IPC。
    static func cached() -> Result {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    /// 合并并异步读取 WindowServer；completion 总在主线程执行。
    static func refresh(_ completion: @escaping (Snapshot) -> Void) {
        lock.lock()
        waiters.append(completion)
        guard !refreshInFlight else { lock.unlock(); return }
        refreshInFlight = true
        lock.unlock()

        queue.async {
            let liveness = liveWindowIDsBlocking()
            let snapshot = Snapshot(result: probeBlocking(),
                                    liveWindowIDs: liveness.liveWindowIDs,
                                    unknownWindowIDs: liveness.unknownWindowIDs,
                                    livenessComplete: liveness.isComplete)
            lock.lock()
            latest = snapshot.result
            let completions = waiters
            waiters.removeAll()
            refreshInFlight = false
            lock.unlock()
            DispatchQueue.main.async { completions.forEach { $0(snapshot) } }
        }
    }

    /// Dock 点击时，应用激活触发的全量对账可能仍在枚举其他 Space。
    /// 只读当前屏幕，直接在调用方的后台线程执行，不排在对账后面，也不改共享快照。
    static func onScreenBlocking() -> Result {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return probeBlocking()
    }

    // CLI 进程没有交互主线程；诊断模式仍复用同一份解析实现。
    static func probeForDiagnostics() -> Result { probeBlocking() }
    static func liveWindowIDsForDiagnostics() -> [pid_t: Set<CGWindowID>] {
        liveWindowIDsBlocking().liveWindowIDs
    }

    // MARK: - WindowServer reads (background only)

    private static func probeBlocking() -> Result {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return .empty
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

    private struct LivenessResult {
        var liveWindowIDs: [pid_t: Set<CGWindowID>]
        var unknownWindowIDs: [pid_t: Set<CGWindowID>]
        var isComplete: Bool
    }

    /// `.optionAll` 会列出 orderOut 的隐形窗，因此不上屏的窗口还必须确认归属某个 Space。
    /// 每个结论保留“活着 / 不在 Space / 未知”三态，避免把私有 API 的失败当作窗口已关闭。
    private static func liveWindowIDsBlocking() -> LivenessResult {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return LivenessResult(liveWindowIDs: [:], unknownWindowIDs: [:], isComplete: false)
        }
        var liveWindowIDs: [pid_t: Set<CGWindowID>] = [:]
        var unknownWindowIDs: [pid_t: Set<CGWindowID>] = [:]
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
            let pid = pid_t(owner.int32Value)
            let onScreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            if onScreen {
                liveWindowIDs[pid, default: []].insert(wid)
                continue
            }
            switch cgsWindowSpaceMembership(wid) {
            case .belongsToSpace:
                liveWindowIDs[pid, default: []].insert(wid)
            case .unknown:
                unknownWindowIDs[pid, default: []].insert(wid)
            case .noSpace:
                continue
            }
        }
        return LivenessResult(liveWindowIDs: liveWindowIDs,
                              unknownWindowIDs: unknownWindowIDs,
                              isComplete: true)
    }
}
