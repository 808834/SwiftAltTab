import Foundation

/// 窗口模型的纯状态核心。
///
/// 不读 AX、不访问 WindowServer，也不触碰 UI；输入已经归一化的物理 `AXWindow`，输出 MRU、
/// 墓碑和对账代次的下一状态。这样异步编排留在 `WindowStore`，而顺序/删除规则只有一个入口。
struct WindowReducer {
    enum Insertion {
        case alreadyPresent
        case appended
        case restored(index: Int)
    }

    /// 调用方只描述观测事实；连续缺席阈值与计数留在 reducer 内部。
    enum Presence {
        case present
        case unknown
        case absent
    }

    enum PresenceDecision {
        case retain
        case evict(missingCount: Int)
    }

    private struct Tombstone {
        let mruIndex: Int
        let savedAt: Date
    }

    private static let tombstoneTTL: TimeInterval = 600
    private static let missingThreshold = 3

    private(set) var mru: [AXWindow] = []
    private var tombstones: [String: Tombstone] = [:]
    /// 只有完整 AX 与 WindowServer 观测都确认缺席时才递增；键用对象身份，避免同标题窗口串扰。
    private var missingCounts: [ObjectIdentifier: Int] = [:]
    private var reconciliationGenerations: [pid_t: UInt64] = [:]

    mutating func sortMRU(rank: (_ window: AXWindow, _ fallbackIndex: Int) -> Int) {
        mru = mru.enumerated()
            .map { (window: $0.element, rank: rank($0.element, $0.offset), index: $0.offset) }
            .sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index < $1.index }
            .map(\.window)
    }

    @discardableResult
    mutating func insertIfNeeded(_ window: AXWindow, freezeOrdering: Bool, now: Date = Date()) -> Insertion {
        guard !mru.contains(where: { $0 === window }) else { return .alreadyPresent }
        if !freezeOrdering, let index = consumeTombstone(for: window, now: now) {
            let clamped = min(index, mru.count)
            mru.insert(window, at: clamped)
            return .restored(index: clamped)
        }
        mru.append(window)
        return .appended
    }

    /// 将窗口提到 MRU 队首。面板冻结期间仍允许首次插入，但不重排。
    @discardableResult
    mutating func touch(_ window: AXWindow, freezeOrdering: Bool, now: Date = Date()) -> Insertion {
        let insertion = insertIfNeeded(window, freezeOrdering: freezeOrdering, now: now)
        guard !freezeOrdering else { return insertion }
        guard let index = mru.firstIndex(where: { $0 === window }), index != 0 else { return insertion }
        mru.remove(at: index)
        mru.insert(window, at: 0)
        return insertion
    }

    /// 从 MRU 摘掉一个物理窗口，并保存它的位置以应对短暂的 AX 误删。
    @discardableResult
    mutating func evict(_ window: AXWindow, now: Date = Date()) -> Bool {
        missingCounts.removeValue(forKey: ObjectIdentifier(window))
        guard let index = mru.firstIndex(where: { $0 === window }) else { return false }
        pruneTombstones(now: now)
        tombstones[tombstoneKey(window)] = Tombstone(mruIndex: index, savedAt: now)
        mru.remove(at: index)
        return true
    }

    /// 应用退出不是“窗口抖动”，无需生成可恢复的墓碑。
    mutating func removeAll(pid: pid_t) {
        for window in mru where window.pid == pid {
            missingCounts.removeValue(forKey: ObjectIdentifier(window))
        }
        mru.removeAll { $0.pid == pid }
        reconciliationGenerations.removeValue(forKey: pid)
    }

    /// 归约一次物理窗口存活观测。`.unknown` 不清零也不递增，防止 WindowServer 失败改变删除结论。
    mutating func reconcilePresence(of window: AXWindow, as presence: Presence) -> PresenceDecision {
        let key = ObjectIdentifier(window)
        switch presence {
        case .present:
            missingCounts.removeValue(forKey: key)
            return .retain
        case .unknown:
            return .retain
        case .absent:
            let next = (missingCounts[key] ?? 0) + 1
            missingCounts[key] = next
            return next >= Self.missingThreshold ? .evict(missingCount: next) : .retain
        }
    }

    mutating func beginReconciliation(pid: pid_t) -> UInt64 {
        let next = (reconciliationGenerations[pid] ?? 0) &+ 1
        reconciliationGenerations[pid] = next
        return next
    }

    func isCurrentReconciliation(pid: pid_t, generation: UInt64) -> Bool {
        reconciliationGenerations[pid] == generation
    }

    private mutating func consumeTombstone(for window: AXWindow, now: Date) -> Int? {
        guard let tombstone = tombstones.removeValue(forKey: tombstoneKey(window)),
              now.timeIntervalSince(tombstone.savedAt) < Self.tombstoneTTL else { return nil }
        return tombstone.mruIndex
    }

    private mutating func pruneTombstones(now: Date) {
        tombstones = tombstones.filter { now.timeIntervalSince($0.value.savedAt) < Self.tombstoneTTL }
    }

    private func tombstoneKey(_ window: AXWindow) -> String {
        if let wid = window.cgWindowID { return "\(window.pid)#\(wid)" }
        // 没有 wid 时不能只按标题：浏览器空白页、IDE 的 Untitled 窗口经常同名。
        // frame 不是永久身份，但在短暂 AX 抖动后的复活窗口中足够稳定，能避免两块同名窗口互相吞墓碑。
        let frame = window.frame
        let x = Int(frame.origin.x.rounded())
        let y = Int(frame.origin.y.rounded())
        let width = Int(frame.width.rounded())
        let height = Int(frame.height.rounded())
        return "\(window.pid)#t:\(window.title)#r:\(window.role ?? "")#s:\(window.subrole ?? "")"
            + "#b:\(window.hasMinimizeButton ? 1 : 0):\(window.hasCloseButton ? 1 : 0)"
            + "#f:\(x),\(y),\(width),\(height)"
    }
}
