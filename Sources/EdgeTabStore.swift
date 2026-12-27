import AppKit
import Carbon.HIToolbox
import Foundation

/// Microsoft Edge 最近标签页的纯状态归约器（无 AppleEvent / AX / UI 依赖，可直接做确定性回归测试）。
///
/// 核心规则：
/// 1. 全局最多混入 `maxRecentTabs`（默认 3）个最近访问的 Edge 标签页（若打开了超过 3 个独立 Edge 窗口，
///    则至少保留每个物理窗口各自的当前激活标签，确保没有任何物理窗口从切换器中消失）。
/// 2. 已展开为标签卡片的 Edge 窗口不再保留原始整窗卡片，避免同一当前网页重复占两个坑位。
/// 3. 每个标签与普通应用窗口共享同一个单调递增的全局 `usageTick`，按真实访问先后混排：
///    无论是「Edge Tab A ↔ Edge Tab B」还是「Edge Tab A ↔ 终端 ↔ Edge Tab B」，按一次 `Option+Tab`
///    始终回到刚刚看过的那一项。
struct EdgeTabTracker {
    static let maxRecentTabs = 3

    struct TabSnapshot: Equatable {
        let id: String
        let index: Int      // 1-based（与 Edge AppleScript `active tab index` 一致）
        let title: String
    }

    struct BrowserWindowSnapshot: Equatable {
        let id: String
        let title: String
        let frame: CGRect
        let activeTabIndex: Int
        let tabs: [TabSnapshot]

        var activeTab: TabSnapshot? {
            if activeTabIndex >= 1, activeTabIndex <= tabs.count {
                return tabs[activeTabIndex - 1]
            }
            return tabs.first { $0.index == activeTabIndex } ?? tabs.first
        }
    }

    struct HostWindow {
        let key: ObjectIdentifier
        let cgWindowID: CGWindowID?
        let isEdge: Bool
        let title: String
        let frame: CGRect
        let lastUsedTick: UInt64
        let mruOrder: Int
    }

    struct TabTarget: Equatable {
        let aeWindowID: String
        let tabID: String
        let tabIndex: Int
        let title: String
        let isActiveInWindow: Bool

        var cacheKey: String { "edge-tab:\(tabID)" }
    }

    enum MergedEntry: Equatable {
        case hostWindow(ObjectIdentifier)
        case edgeTab(hostKey: ObjectIdentifier, target: TabTarget)
    }

    private struct TabHistory {
        var lastUsedTick: UInt64
        var lastKnownTitle: String
    }

    private(set) var snapshots: [BrowserWindowSnapshot] = []
    private var tabHistory: [String: TabHistory] = [:]
    /// 每个 Edge 窗口上一次观测到的激活标签 ID；只有激活标签真正变化时才推进该标签的 tick，
    /// 避免后台定期对账把未操作的 Edge 标签误提到其他前台应用之前。
    private var observedActiveTabByWindow: [String: String] = [:]
    /// 物理窗口 ObjectIdentifier → Edge AppleScript window.id 的粘性绑定（跨最小化/跨 Space 保持配对）。
    private var boundAEWindowIDByHost: [ObjectIdentifier: String] = [:]

    var trackedTabKeys: Set<String> {
        Set(tabHistory.keys.map { "edge-tab:\($0)" })
    }

    mutating func clear() {
        snapshots = []
        tabHistory.removeAll()
        observedActiveTabByWindow.removeAll()
        boundAEWindowIDByHost.removeAll()
    }

    /// 合入一轮来自 Edge 的窗口与标签快照，清理已关闭标签，并为新激活标签分配使用代次。
    /// 返回当前各 Edge 窗口的激活标签 ID 列表。
    @discardableResult
    mutating func applySnapshot(
        _ incoming: [BrowserWindowSnapshot],
        edgeIsFrontmost: Bool,
        allocateTick: () -> UInt64
    ) -> [String: String] {
        snapshots = incoming

        var liveTabIDs = Set<String>()
        var liveWindowIDs = Set<String>()
        for win in incoming {
            liveWindowIDs.insert(win.id)
            for tab in win.tabs {
                liveTabIDs.insert(tab.id)
                if var existing = tabHistory[tab.id] {
                    existing.lastKnownTitle = tab.title
                    tabHistory[tab.id] = existing
                }
            }
        }

        // 剔除已关闭的标签与已关闭的窗口记录
        tabHistory = tabHistory.filter { liveTabIDs.contains($0.key) }
        observedActiveTabByWindow = observedActiveTabByWindow.filter { liveWindowIDs.contains($0.key) }
        boundAEWindowIDByHost = boundAEWindowIDByHost.filter { liveWindowIDs.contains($0.value) }

        var activeMap: [String: String] = [:]
        for win in incoming {
            guard let active = win.activeTab else { continue }
            activeMap[win.id] = active.id
            let previousActive = observedActiveTabByWindow[win.id]
            observedActiveTabByWindow[win.id] = active.id

            if previousActive != active.id {
                if previousActive == nil && !edgeIsFrontmost {
                    // 冷启动首次发现后台 Edge 窗口：只建档（tick = 0，实际排序走宿主窗口 lastUsedTick），不抢当前前台应用位次。
                    if tabHistory[active.id] == nil {
                        tabHistory[active.id] = TabHistory(lastUsedTick: 0, lastKnownTitle: active.title)
                    }
                } else {
                    tabHistory[active.id] = TabHistory(lastUsedTick: allocateTick(), lastKnownTitle: active.title)
                }
            } else if tabHistory[active.id] == nil {
                let tick = edgeIsFrontmost ? allocateTick() : 0
                tabHistory[active.id] = TabHistory(lastUsedTick: tick, lastKnownTitle: active.title)
            }
        }
        return activeMap
    }

    /// 用户在切换器中选中某个 Edge 标签时立即乐观更新内存状态，保证连续快速 `Option+Tab` 立即反映新顺序。
    mutating func noteTabSelected(_ target: TabTarget, tick: UInt64) {
        tabHistory[target.tabID] = TabHistory(lastUsedTick: tick, lastKnownTitle: target.title)
        observedActiveTabByWindow[target.aeWindowID] = target.tabID

        guard let winIdx = snapshots.firstIndex(where: { $0.id == target.aeWindowID }) else { return }
        let win = snapshots[winIdx]
        if let tab = win.tabs.first(where: { $0.id == target.tabID }) {
            snapshots[winIdx] = BrowserWindowSnapshot(
                id: win.id,
                title: tab.title.isEmpty ? win.title : tab.title,
                frame: win.frame,
                activeTabIndex: tab.index,
                tabs: win.tabs
            )
        }
    }

    /// 将物理窗口列表与 Edge 最近标签按全局 `usageTick` 混排。
    mutating func merge(
        hosts: [HostWindow],
        maxTabs: Int = EdgeTabTracker.maxRecentTabs
    ) -> [MergedEntry] {
        guard !snapshots.isEmpty, maxTabs > 0 else {
            return hosts.map { .hostWindow($0.key) }
        }

        let edgeHosts = hosts.filter(\.isEdge)
        guard !edgeHosts.isEmpty else {
            return hosts.map { .hostWindow($0.key) }
        }

        let matchedByHost = matchWindows(edgeHosts: edgeHosts, aeWindows: snapshots)
        guard !matchedByHost.isEmpty else {
            return hosts.map { .hostWindow($0.key) }
        }

        // 1. 每个成功匹配的物理 Edge 窗口必须包含其当前激活标签（代表该物理窗口，effectiveTick 取宿主窗口与标签的较大值）
        struct CandidateTab {
            let host: HostWindow
            let aeWindow: BrowserWindowSnapshot
            let tab: TabSnapshot
            let isActive: Bool
            let effectiveTick: UInt64
            let distanceToActive: Int
        }

        var activeCandidates: [CandidateTab] = []
        var backgroundCandidates: [CandidateTab] = []
        var expandedHostKeys = Set<ObjectIdentifier>()

        for host in edgeHosts {
            guard let aeWin = matchedByHost[host.key], !aeWin.tabs.isEmpty,
                  let active = aeWin.activeTab else { continue }
            expandedHostKeys.insert(host.key)
            let activeHistTick = tabHistory[active.id]?.lastUsedTick ?? 0
            let activeTick = max(host.lastUsedTick, activeHistTick)
            activeCandidates.append(CandidateTab(
                host: host,
                aeWindow: aeWin,
                tab: active,
                isActive: true,
                effectiveTick: activeTick,
                distanceToActive: 0
            ))

            for tab in aeWin.tabs where tab.id != active.id {
                let histTick = tabHistory[tab.id]?.lastUsedTick ?? 0
                backgroundCandidates.append(CandidateTab(
                    host: host,
                    aeWindow: aeWin,
                    tab: tab,
                    isActive: false,
                    effectiveTick: histTick,
                    distanceToActive: abs(tab.index - active.index)
                ))
            }
        }

        guard !activeCandidates.isEmpty else {
            return hosts.map { .hostWindow($0.key) }
        }

        // 2. 在激活标签之外，按最近访问顺序补齐后台标签，使 Edge 标签总数不超过 max(maxTabs, 激活窗口数)
        let quota = max(maxTabs, activeCandidates.count)
        let remainingSlots = max(0, quota - activeCandidates.count)

        let sortedBackground = backgroundCandidates.sorted { lhs, rhs in
            if lhs.effectiveTick != rhs.effectiveTick {
                return lhs.effectiveTick > rhs.effectiveTick
            }
            if lhs.host.mruOrder != rhs.host.mruOrder {
                return lhs.host.mruOrder < rhs.host.mruOrder
            }
            if lhs.distanceToActive != rhs.distanceToActive {
                return lhs.distanceToActive < rhs.distanceToActive
            }
            return lhs.tab.index < rhs.tab.index
        }
        let chosenTabs = activeCandidates + Array(sortedBackground.prefix(remainingSlots))

        // 3. 与未展开的普通窗口统一按 effectiveTick 降序混排
        struct RankedItem {
            let entry: MergedEntry
            let tick: UInt64
            let primaryOrder: Int
            let secondaryOrder: Int
        }

        var ranked: [RankedItem] = []
        for host in hosts where !expandedHostKeys.contains(host.key) {
            ranked.append(RankedItem(
                entry: .hostWindow(host.key),
                tick: host.lastUsedTick,
                primaryOrder: host.mruOrder,
                secondaryOrder: 0
            ))
        }

        for candidate in chosenTabs {
            let displayTitle = candidate.tab.title.isEmpty ? candidate.aeWindow.title : candidate.tab.title
            let target = TabTarget(
                aeWindowID: candidate.aeWindow.id,
                tabID: candidate.tab.id,
                tabIndex: candidate.tab.index,
                title: displayTitle,
                isActiveInWindow: candidate.isActive
            )
            ranked.append(RankedItem(
                entry: .edgeTab(hostKey: candidate.host.key, target: target),
                tick: candidate.effectiveTick,
                primaryOrder: candidate.host.mruOrder,
                secondaryOrder: candidate.isActive ? 0 : (1000 + candidate.distanceToActive)
            ))
        }

        ranked.sort { lhs, rhs in
            if lhs.tick != rhs.tick { return lhs.tick > rhs.tick }
            if lhs.primaryOrder != rhs.primaryOrder { return lhs.primaryOrder < rhs.primaryOrder }
            return lhs.secondaryOrder < rhs.secondaryOrder
        }

        return ranked.map(\.entry)
    }

    // MARK: - 物理 AXWindow 与 Edge 脚本窗口配对

    private mutating func matchWindows(
        edgeHosts: [HostWindow],
        aeWindows: [BrowserWindowSnapshot]
    ) -> [ObjectIdentifier: BrowserWindowSnapshot] {
        let validAE = aeWindows.filter { !$0.tabs.isEmpty }
        guard !validAE.isEmpty else { return [:] }

        // 单窗口最常见快速路径
        if edgeHosts.count == 1, validAE.count == 1 {
            boundAEWindowIDByHost[edgeHosts[0].key] = validAE[0].id
            return [edgeHosts[0].key: validAE[0]]
        }

        var result: [ObjectIdentifier: BrowserWindowSnapshot] = [:]
        var usedAEIDs = Set<String>()
        let aeByID = Dictionary(uniqueKeysWithValues: validAE.map { ($0.id, $0) })

        // 1. 先尝试粘性绑定（需标题或尺寸仍合理对应，防止极端情况下窗口号漂移）
        for host in edgeHosts {
            if let boundID = boundAEWindowIDByHost[host.key],
               let ae = aeByID[boundID],
               !usedAEIDs.contains(boundID),
               (framesMatch(host.frame, ae.frame, tolerance: 24) || titlesCorrespond(axTitle: host.title, ae: ae)) {
                result[host.key] = ae
                usedAEIDs.insert(boundID)
            }
        }

        // 2. 按几何位置 + 激活标签标题前缀匹配
        for host in edgeHosts where result[host.key] == nil {
            let candidates = validAE.filter { !usedAEIDs.contains($0.id) }
            if let exact = candidates.first(where: {
                framesMatch(host.frame, $0.frame, tolerance: 16) && titlesCorrespond(axTitle: host.title, ae: $0)
            }) ?? candidates.first(where: {
                framesMatch(host.frame, $0.frame, tolerance: 16)
            }) ?? candidates.first(where: {
                titlesCorrespond(axTitle: host.title, ae: $0)
            }) {
                result[host.key] = exact
                usedAEIDs.insert(exact.id)
                boundAEWindowIDByHost[host.key] = exact.id
            }
        }

        // 3. 若刚好只剩一对未匹配窗口，直接兜底配对
        let unmatchedHosts = edgeHosts.filter { result[$0.key] == nil }
        let unmatchedAE = validAE.filter { !usedAEIDs.contains($0.id) }
        if unmatchedHosts.count == 1, unmatchedAE.count == 1 {
            result[unmatchedHosts[0].key] = unmatchedAE[0]
            boundAEWindowIDByHost[unmatchedHosts[0].key] = unmatchedAE[0].id
        }

        return result
    }

    private func framesMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        guard a.width > 0, b.width > 0 else { return false }
        return abs(a.minX - b.minX) <= tolerance
            && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }

    private func titlesCorrespond(axTitle: String, ae: BrowserWindowSnapshot) -> Bool {
        guard !axTitle.isEmpty else { return false }
        if let activeTitle = ae.activeTab?.title, !activeTitle.isEmpty, axTitle.hasPrefix(activeTitle) {
            return true
        }
        return !ae.title.isEmpty && axTitle.hasPrefix(ae.title)
    }
}

// MARK: - 专用后台 OSA 线程与主线程协调器

/// 维护 Microsoft Edge 最近 3 个标签页的后台同步、缩略图采样与精确标签激活。
///
/// OSA (`NSAppleScript`) 组件实例具有线程亲和性，绝不能在主线程或跨随机 GCD 线程并发调用；
/// 这里使用一条常驻后台 RunLoop 线程预编译脚本并通过 AppleEvent 子程序调用，
/// 单次读取仅约 2~5 ms，且内建 1 秒硬超时，绝不阻塞主线程、`CGEventTap` 或 `AXWorker`。
final class EdgeTabStore {
    static let shared = EdgeTabStore()
    static let bundleID = "com.microsoft.edgemac"

    private static let enabledKey = "integrateEdgeRecentTabs"
    static var isEnabled: Bool = UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: enabledKey)
            shared.handleEnabledChanged()
        }
    }

    struct ResolvedTabEntry {
        let window: AXWindow
        let target: EdgeTabTracker.TabTarget
    }

    enum SwitcherItem {
        case window(AXWindow)
        case edgeTab(ResolvedTabEntry)
    }

    private var tracker = EdgeTabTracker()
    private var workerRunLoop: CFRunLoop?
    private var workerThread: Thread?
    private let workerReady = DispatchSemaphore(value: 0)

    /// 仅在 worker 线程内访问
    private var compiledScript: NSAppleScript?
    private var automationDenied = false

    /// 主线程防抖与状态追踪
    private var syncWorkItem: DispatchWorkItem?
    private var syncInFlight = false
    private var pendingResync = false
    private var thumbnailCaptureWorkItem: DispatchWorkItem?
    private var edgeWasFrontmost = false

    private init() {}

    func start() {
        ensureWorkerStarted()
        guard Self.isEnabled, isEdgeRunning else { return }
        edgeWasFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.bundleID
        scheduleSync(delay: .milliseconds(50))
    }

    var isEdgeRunning: Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == Self.bundleID && !$0.isTerminated
        }
    }

    static func isEdge(_ app: NSRunningApplication?) -> Bool {
        app?.bundleIdentifier == bundleID
    }

    private func handleEnabledChanged() {
        if Self.isEnabled {
            resetAutomationDenied()
            if isEdgeRunning {
                scheduleSync(delay: .milliseconds(10))
            }
        } else {
            syncWorkItem?.cancel()
            syncWorkItem = nil
            thumbnailCaptureWorkItem?.cancel()
            thumbnailCaptureWorkItem = nil
            tracker.clear()
            ThumbnailStore.shared.clearTabThumbnails()
        }
    }

    func resetAutomationDenied() {
        performOnWorker { [weak self] in
            self?.automationDenied = false
        }
    }

    // MARK: - 生命周期事件钩子（主线程）

    func handleAppActivated(_ app: NSRunningApplication) {
        guard Self.isEnabled else { return }
        let nowEdge = Self.isEdge(app)
        if nowEdge {
            edgeWasFrontmost = true
            scheduleSync(delay: .milliseconds(25))
        } else if edgeWasFrontmost {
            edgeWasFrontmost = false
            // 离开 Edge 时补做一次静默同步，及时剔除刚才在 Edge 内随手关掉的后台标签。
            scheduleSync(delay: .milliseconds(40))
        }
    }

    func handleAppTerminated(bundleIdentifier: String?) {
        guard bundleIdentifier == Self.bundleID else { return }
        syncWorkItem?.cancel()
        syncWorkItem = nil
        thumbnailCaptureWorkItem?.cancel()
        thumbnailCaptureWorkItem = nil
        edgeWasFrontmost = false
        tracker.clear()
        ThumbnailStore.shared.clearTabThumbnails()
    }

    func scheduleSync(delay: DispatchTimeInterval = .milliseconds(30)) {
        guard Self.isEnabled, isEdgeRunning else { return }
        ensureWorkerStarted()
        syncWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.performSync()
        }
        syncWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - 供 SwitcherSession 同步读取（0 阻塞）与激活

    func expandForSwitcher(windows: [AXWindow]) -> [SwitcherItem] {
        guard Self.isEnabled,
              windows.contains(where: { Self.isEdge($0.runningApp) }) else {
            return windows.map { .window($0) }
        }

        let byKey = Dictionary(uniqueKeysWithValues: windows.map { (ObjectIdentifier($0), $0) })
        let hosts = windows.enumerated().map { idx, win in
            EdgeTabTracker.HostWindow(
                key: ObjectIdentifier(win),
                cgWindowID: win.cgWindowID,
                isEdge: Self.isEdge(win.runningApp),
                title: win.title,
                frame: win.frame,
                lastUsedTick: win.lastUsedTick,
                mruOrder: idx
            )
        }

        let merged = tracker.merge(hosts: hosts)
        return merged.compactMap { entry -> SwitcherItem? in
            switch entry {
            case .hostWindow(let key):
                return byKey[key].map { .window($0) }
            case .edgeTab(let hostKey, let target):
                guard let win = byKey[hostKey] else { return nil }
                return .edgeTab(ResolvedTabEntry(window: win, target: target))
            }
        }
    }

    func activateTab(_ target: EdgeTabTracker.TabTarget, in window: AXWindow) {
        // 切换离开当前激活标签前，把窗口当前缓存的最后一帧归档到旧激活标签名下
        if !target.isActiveInWindow,
           let previousActive = tracker.snapshots.first(where: { $0.id == target.aeWindowID })?.activeTab {
            ThumbnailStore.shared.preserveCurrentWindowImage(
                windowID: window.cgWindowID,
                forTabKey: "edge-tab:\(previousActive.id)"
            )
        }

        let tick = WindowStore.shared.nextUsageTick()
        tracker.noteTabSelected(target, tick: tick)

        ensureWorkerStarted()
        performOnWorker { [weak self] in
            guard let self, !self.automationDenied else { return }
            let ok = self.invokeActivateTab(
                windowID: target.aeWindowID,
                tabID: target.tabID,
                hintedIndex: target.tabIndex
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !ok {
                    Log.write("Edge 标签切换未命中 tab=\(target.tabID)，触发重新对账")
                }
                self.scheduleSync(delay: .milliseconds(120))
            }
        }
    }

    // MARK: - 内部同步与缩略图采样

    private func performSync() {
        syncWorkItem = nil
        guard Self.isEnabled, isEdgeRunning else { return }
        if syncInFlight {
            pendingResync = true
            return
        }
        syncInFlight = true
        performOnWorker { [weak self] in
            guard let self else { return }
            let result = self.invokeFetchSnapshots()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.syncInFlight = false
                if let snapshots = result, Self.isEnabled {
                    let edgeFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.bundleID
                    _ = self.tracker.applySnapshot(snapshots, edgeIsFrontmost: edgeFront) {
                        WindowStore.shared.nextUsageTick()
                    }
                    ThumbnailStore.shared.pruneTabThumbnails(keeping: self.tracker.trackedTabKeys)
                    if edgeFront {
                        self.scheduleActiveTabThumbnailCapture()
                    }
                }
                if self.pendingResync {
                    self.pendingResync = false
                    self.scheduleSync(delay: .milliseconds(30))
                }
            }
        }
    }

    /// 标签切换渲染稳定后（180 ms）给当前激活标签拍一张快照存入 `ThumbnailStore`。
    private func scheduleActiveTabThumbnailCapture() {
        thumbnailCaptureWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, Self.isEnabled,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.bundleID else { return }
            let edgeWindows = WindowStore.shared.mru.filter {
                Self.isEdge($0.runningApp) && !$0.isMinimized && !$0.runningApp.isHidden
            }
            let items = self.expandForSwitcher(windows: edgeWindows)
            for case let .edgeTab(resolved) in items where resolved.target.isActiveInWindow {
                guard let wid = resolved.window.cgWindowID else { continue }
                let expectedTabID = resolved.target.tabID
                let expectedWinID = resolved.target.aeWindowID
                let cacheKey = resolved.target.cacheKey
                // 校验此刻该标签仍是该窗口的激活标签，避免把刚切走的画面存错键
                guard self.tracker.snapshots.first(where: { $0.id == expectedWinID })?.activeTab?.id == expectedTabID
                else { continue }
                ThumbnailStore.shared.captureTabSnapshot(windowID: wid, forTabKey: cacheKey)
                break
            }
        }
        thumbnailCaptureWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180), execute: item)
    }

    // MARK: - Worker 线程与预编译 AppleScript

    private func ensureWorkerStarted() {
        guard workerThread == nil else { return }
        let t = Thread { [weak self] in
            guard let self else { return }
            self.workerRunLoop = CFRunLoopGetCurrent()
            RunLoop.current.add(NSMachPort(), forMode: .default)
            self.compileScriptOnWorker()
            self.workerReady.signal()
            while !Thread.current.isCancelled {
                RunLoop.current.run(mode: .default, before: .distantFuture)
            }
        }
        t.name = "com.swiftalttab.edgetabs"
        t.qualityOfService = .userInitiated
        t.start()
        workerThread = t
        workerReady.wait()
    }

    private func performOnWorker(_ block: @escaping () -> Void) {
        guard let rl = workerRunLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    private static let scriptSource = """
    on fetchedgetabs()
        with timeout of 1 second
            tell application id "com.microsoft.edgemac"
                if not running then return {}
                set out to {}
                repeat with w in every window
                    try
                        set winID to (id of w) as text
                        set winName to (name of w) as text
                        set {bL, bT, bR, bB} to bounds of w
                        set winBounds to {bL as integer, bT as integer, bR as integer, bB as integer}
                        set activeIdx to (active tab index of w) as integer
                        set tabIDs to id of every tab of w
                        set tabTitles to title of every tab of w
                        set end of out to {winID, winName, winBounds, activeIdx, tabIDs, tabTitles}
                    end try
                end repeat
                return out
            end tell
        end timeout
    end fetchedgetabs

    on activateedgetab(targetWinID, targetTabID, hintedIndex)
        with timeout of 1 second
            tell application id "com.microsoft.edgemac"
                if not running then return false
                try
                    set w to first window whose id is targetWinID
                    set tabIDs to id of every tab of w
                    set tabCount to count of tabIDs
                    if hintedIndex >= 1 and hintedIndex <= tabCount then
                        if ((item hintedIndex of tabIDs) as text) is targetTabID then
                            set active tab index of w to hintedIndex
                            return true
                        end if
                    end if
                    repeat with i from 1 to tabCount
                        if ((item i of tabIDs) as text) is targetTabID then
                            set active tab index of w to i
                            return true
                        end if
                    end repeat
                end try
                repeat with w2 in every window
                    try
                        set tabIDs2 to id of every tab of w2
                        repeat with j from 1 to (count of tabIDs2)
                            if ((item j of tabIDs2) as text) is targetTabID then
                                set active tab index of w2 to j
                                return true
                            end if
                        end repeat
                    end try
                end repeat
                return false
            end tell
        end timeout
    end activateedgetab
    """

    private func compileScriptOnWorker() {
        let script = NSAppleScript(source: Self.scriptSource)
        var error: NSDictionary?
        if script?.compileAndReturnError(&error) == true {
            compiledScript = script
        } else {
            Log.write("Edge 脚本编译失败：\(error ?? [:])")
        }
    }

    private func makeSubroutineEvent(name: String, arguments: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(NSAppleEventDescriptor(string: name), forKeyword: AEKeyword(keyASSubroutineName))
        let params = NSAppleEventDescriptor.list()
        for (idx, arg) in arguments.enumerated() {
            params.insert(arg, at: idx + 1)
        }
        event.setParam(params, forKeyword: AEKeyword(keyDirectObject))
        return event
    }

    private func handleScriptError(_ error: NSDictionary, context: String) {
        let code = (error[NSAppleScript.errorNumber] as? Int) ?? 0
        if code == -1743 {
            automationDenied = true
            Log.write("未获 Microsoft Edge 自动化授权 (-1743)，已自动退回单窗口模式；可在「系统设置 → 隐私与安全性 → 自动化」中开启")
        } else if code != -600 && code != -1712 {
            Log.write("Edge 脚本调用失败 (\(context), code=\(code))")
        }
    }

    private func invokeFetchSnapshots() -> [EdgeTabTracker.BrowserWindowSnapshot]? {
        guard !automationDenied, let script = compiledScript else { return nil }
        let event = makeSubroutineEvent(name: "fetchedgetabs", arguments: [])
        var error: NSDictionary?
        let reply = script.executeAppleEvent(event, error: &error)
        if let error {
            handleScriptError(error, context: "fetch")
            return nil
        }
        return Self.parseWindows(from: reply)
    }

    private func invokeActivateTab(windowID: String, tabID: String, hintedIndex: Int) -> Bool {
        guard !automationDenied, let script = compiledScript else { return false }
        let event = makeSubroutineEvent(
            name: "activateedgetab",
            arguments: [
                NSAppleEventDescriptor(string: windowID),
                NSAppleEventDescriptor(string: tabID),
                NSAppleEventDescriptor(int32: Int32(hintedIndex))
            ]
        )
        var error: NSDictionary?
        let reply = script.executeAppleEvent(event, error: &error)
        if let error {
            handleScriptError(error, context: "activate")
            return false
        }
        return reply.booleanValue
    }

    private static func parseWindows(from listDesc: NSAppleEventDescriptor) -> [EdgeTabTracker.BrowserWindowSnapshot] {
        let count = listDesc.numberOfItems
        guard count > 0 else { return [] }
        var windows: [EdgeTabTracker.BrowserWindowSnapshot] = []
        windows.reserveCapacity(count)

        for i in 1...count {
            guard let item = listDesc.atIndex(i), item.numberOfItems >= 6,
                  let winID = item.atIndex(1)?.stringValue, !winID.isEmpty else { continue }
            let winName = item.atIndex(2)?.stringValue ?? ""
            let frame = parseBounds(item.atIndex(3))
            let activeIdx = Int(item.atIndex(4)?.int32Value ?? 1)
            let tabIDs = parseStringList(item.atIndex(5))
            let tabTitles = parseStringList(item.atIndex(6))
            guard !tabIDs.isEmpty else { continue }

            var tabs: [EdgeTabTracker.TabSnapshot] = []
            tabs.reserveCapacity(tabIDs.count)
            for idx in 0..<tabIDs.count {
                let tid = tabIDs[idx]
                guard !tid.isEmpty else { continue }
                let title = idx < tabTitles.count ? tabTitles[idx] : ""
                tabs.append(EdgeTabTracker.TabSnapshot(id: tid, index: idx + 1, title: title))
            }
            guard !tabs.isEmpty else { continue }
            windows.append(EdgeTabTracker.BrowserWindowSnapshot(
                id: winID,
                title: winName,
                frame: frame,
                activeTabIndex: activeIdx,
                tabs: tabs
            ))
        }
        return windows
    }

    private static func parseBounds(_ desc: NSAppleEventDescriptor?) -> CGRect {
        guard let desc else { return .zero }
        if desc.numberOfItems >= 4 {
            let left = CGFloat(desc.atIndex(1)?.int32Value ?? 0)
            let top = CGFloat(desc.atIndex(2)?.int32Value ?? 0)
            let right = CGFloat(desc.atIndex(3)?.int32Value ?? 0)
            let bottom = CGFloat(desc.atIndex(4)?.int32Value ?? 0)
            return CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
        }
        return .zero
    }

    private static func parseStringList(_ desc: NSAppleEventDescriptor?) -> [String] {
        guard let desc else { return [] }
        if desc.descriptorType == typeAEList {
            let count = desc.numberOfItems
            guard count > 0 else { return [] }
            return (1...count).map { desc.atIndex($0)?.stringValue ?? "" }
        }
        if let single = desc.stringValue {
            return [single]
        }
        return []
    }
}
