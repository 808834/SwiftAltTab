import AppKit
import ApplicationServices

/// MRU（最近使用顺序）的唯一真相源。
///
/// **全部状态主线程限定**：AX 回调、NSWorkspace 通知都先 hop 到主线程再改这里。
/// AX 的同步调用一律丢到 `AXWorker` 队列，主线程只做状态更新。
final class WindowStore {
    static let shared = WindowStore()

    /// MRU 有序列表：index 0 = 最近使用（通常就是当前前台窗口）。
    /// 状态变换由 `WindowReducer` 独占，WindowStore 只读取它用于编排和展示。
    var mru: [AXWindow] { reducer.mru }
    private var reducer = WindowReducer()
    private var apps: [pid_t: AppRecord] = [:]
    private let focusCoordinator = FocusCoordinator()
    /// 所有“把某窗口视为刚被使用”的异步来源共用一个代次。晚到的 app 激活枚举只能更新
    /// 窗口属性，不能在较新的 focus / AX 事件之后再重排 MRU。
    private var mruEventGeneration: UInt64 = 0
    /// 窗口与浏览器标签页共享的单调使用时钟（主线程限定）。
    private var usageClock: UInt64 = 0

    func nextUsageTick() -> UInt64 {
        usageClock &+= 1
        return usageClock
    }

    /// 面板显示期间冻结排序。否则自身的切换动作会实时重排列表，导致光标跳动。
    private var freezeOrdering = false

    /// 列表内容变化时通知外部（面板可据此刷新）
    var onChange: (() -> Void)?

    private let myPID = getpid()
    private var started = false

    private init() {}

    // MARK: - 启动

    func start() {
        guard !started, Permissions.accessibilityGranted else { return }
        started = true
        AXWorker.shared.start()
        subscribeWorkspace()
        bootstrap()
    }

    var isReady: Bool { started }

    // MARK: - 切换器展示周期

    /// 由 `SwitcherSession` 调用。面板期间只冻结 MRU 排序；属性与缩略图仍可刷新。
    func beginSwitcherPresentation() {
        freezeOrdering = true
    }

    /// 由 `SwitcherSession` 调用。对账延后到面板淡出之后，避免列表在用户眼前跳动。
    func endSwitcherPresentation() {
        freezeOrdering = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.reconcileAll()
        }
    }

    // MARK: - Bootstrap

    /// 冷启动时没有历史 MRU。用 `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` 的
    /// z-order（前到后）近似 —— 这与「最近使用」高度相关，是最好的冷启动估计。
    private func bootstrap() {
        for app in regularApps() { registerApp(app) }
        let records = Array(apps.values)
        let generations = Dictionary(uniqueKeysWithValues: records.map { ($0.pid, beginReconciliation(for: $0)) })
        SpaceProbe.refresh { [weak self] space in
            guard let self else { return }
            let tasks = records.map { record -> (key: pid_t, work: () -> [AXWindowSnapshot]?) in
                let candidates = self.discoveryCandidates(for: record, live: space.liveWindowIDs)
                return (key: record.pid, work: { record.enumerateBlocking(candidates: candidates) })
            }
            AXWorker.runConcurrently(tasks, budget: 2.0) { [weak self] results in
                guard let self else { return }
                for (pid, snapshots) in results {
                    guard let record = self.apps[pid], let generation = generations[pid],
                          self.isCurrentReconciliation(record, generation) else { continue }
                    self.applySnapshots(snapshots, to: record, levels: space.result.levels,
                                        liveWindowIDs: space.liveWindowIDs[pid] ?? [],
                                        unknownWindowIDs: space.unknownWindowIDs[pid] ?? [],
                                        livenessComplete: space.livenessComplete)
                }
                self.sortForBootstrap(space.result)
                self.refreshDisplayStates(space.result)
                // bootstrap 完成后才开始订阅，避免枚举期间到达的事件打乱初始顺序
                for record in self.apps.values { record.ensureObserving() }
                EdgeTabStore.shared.start()
                ThumbnailStore.shared.prewarmMissing(self.mru.compactMap(\.cgWindowID))
                Log.write("窗口模型就绪，\(self.apps.count) 个应用 / \(self.mru.count) 个窗口")
                self.onChange?()
            }
        }
    }

    /// 冷启动排序：优先沿用上次退出前保存的 MRU 顺序，其次才用窗口层级猜。
    ///
    /// 注意用 `enumerated()` 带上原始下标做次级比较键 —— Swift 的 sort 不保证稳定，
    /// 名次相同的窗口（例如一堆都排在末尾的最小化窗口）每次启动都会被打乱成随机顺序。
    private func sortForBootstrap(_ probe: SpaceProbe.Result) {
        let ranks = MRUStore.loadRanks()
        reducer.sortMRU { window, index in
            MRUStore.bootstrapRank(for: window, ranks: ranks,
                                   zOrder: probe.zOrder, fallbackIndex: index)
        }
        for window in reducer.mru.reversed() {
            window.lastUsedTick = nextUsageTick()
        }

        // 无论历史顺序如何，当前前台窗口一定是「最近使用」的那个
        if let front = NSWorkspace.shared.frontmostApplication,
           let record = apps[front.processIdentifier] {
            AXWorker.shared.queue.async { [weak self] in
                let focused = record.focusedWindowBlocking()
                DispatchQueue.main.async {
                    guard let self, let focused, let window = record.window(for: focused) else { return }
                    self.touch(window)
                }
            }
        }
    }

    // MARK: - 应用注册

    private func regularApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != myPID
        }
    }

    @discardableResult
    private func registerApp(_ app: NSRunningApplication) -> AppRecord? {
        let pid = app.processIdentifier
        guard pid != myPID, app.activationPolicy == .regular else { return nil }
        if let existing = apps[pid] {
            guard existing.representsSameProcess(as: app) else {
                // NSWorkspace 的 terminate 通知并非可靠的进程墓碑。若 PID 已被复用，旧 observer /
                // AX element / 缩略图绝不能继续代表这个新进程。
                Log.write("检测到 PID 复用 pid=\(pid)，重建窗口上下文")
                unregisterApp(pid: pid)
                let record = AppRecord(runningApp: app)
                apps[pid] = record
                return record
            }
            return existing
        }
        let record = AppRecord(runningApp: app)
        apps[pid] = record
        return record
    }

    private func unregisterApp(pid: pid_t) {
        guard let record = apps.removeValue(forKey: pid) else { return }
        let bundleID = record.runningApp.bundleIdentifier
        reducer.removeAll(pid: pid)
        record.stopObserving()
        // 先从 mru 摘掉，再让 AppRecord 释放
        for window in record.allWindows() {
            ThumbnailStore.shared.invalidate(window.cgWindowID)
        }
        EdgeTabStore.shared.handleAppTerminated(bundleIdentifier: bundleID)
        onChange?()
    }

    // MARK: - NSWorkspace 事件

    private func subscribeWorkspace() {
        // 必须用 NSWorkspace.shared.notificationCenter，不是 NotificationCenter.default
        let center = NSWorkspace.shared.notificationCenter

        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                           object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            self?.handleAppActivated(app)
        }

        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                           object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            guard let record = self?.registerApp(app) else { return }
            record.ensureObserving()
            self?.reconcile(record)
            if EdgeTabStore.isEdge(app) {
                EdgeTabStore.shared.scheduleSync(delay: .milliseconds(80))
            }
        }

        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                           object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            self?.unregisterApp(pid: app.processIdentifier)
        }

        // 隐藏 / 取消隐藏 / 切换 Space 只影响显示状态，不影响 MRU 顺序
        for name in [NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshSpaceSnapshot()
            }
        }
    }

    /// app 被激活 → 把它当前聚焦的窗口提到 MRU 队首。
    ///
    /// 只靠 app 激活事件不够（同 app 内换窗口不会触发），所以还要靠
    /// `kAXFocusedWindowChangedNotification` 兜住 app 内部的窗口切换。
    private func handleAppActivated(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != myPID else { return }   // 忽略自己，面板不该污染 MRU
        guard let record = registerApp(app) else { return }
        record.ensureObserving()
        EdgeTabStore.shared.handleAppActivated(app)
        // 当切换器正把最新目标放前面时，其他 app 的激活通常只是较早 intent 的晚到回声。
        // 仍做对账以保持模型完整，但不能让它获得重排 MRU 的资格。
        let mruGeneration = focusCoordinator.permitsObservedFocus(pid: pid) ? beginMRUEvent() : nil
        let generation = beginReconciliation(for: record)
        SpaceProbe.refresh { [weak self] space in
            guard let self, self.isCurrentReconciliation(record, generation) else { return }
            let candidates = self.discoveryCandidates(for: record, live: space.liveWindowIDs)
            AXWorker.shared.queue.async { [weak self] in
                let focused = record.focusedWindowBlocking()
                let snapshots = record.enumerateBlocking(candidates: candidates)
                DispatchQueue.main.async {
                    guard let self, self.isCurrentReconciliation(record, generation) else { return }
                    self.applySnapshots(snapshots, to: record, levels: space.result.levels,
                                        liveWindowIDs: space.liveWindowIDs[record.pid] ?? [],
                                        unknownWindowIDs: space.unknownWindowIDs[record.pid] ?? [],
                                        livenessComplete: space.livenessComplete)

                    // 关键：不能只认 kAXFocusedWindow。实测它对相当多应用读不出来，
                    // 而一旦读不到就什么都不做，该应用的窗口便永远停在 bootstrap 时的位置——
                    // 对最小化/其他空间的窗口来说那就是**列表末尾**，
                    // 表现为「刚从前台切走的应用反而排在最后」。
                    guard let mruGeneration, self.isCurrentMRUEvent(mruGeneration) else { return }
                    if let focused, let window = record.window(for: focused) {
                        self.touch(window)
                    } else if let window = self.likelyActiveWindow(of: record) {
                        self.touch(window)
                    }
                }
            }
        }
    }

    /// 回退：在该应用的窗口里挑「最像用户正在用的那个」。
    /// 优先当前空间上未最小化、且窗口层级最靠前的；都没有则取该应用在 MRU 里最靠前的。
    private func likelyActiveWindow(of record: AppRecord) -> AXWindow? {
        let candidates = record.allWindows()
        guard !candidates.isEmpty else { return nil }
        let zOrder = SpaceProbe.cached().zOrder
        let onScreen = candidates.compactMap { window -> (AXWindow, Int)? in
            guard !window.isMinimized, let id = window.cgWindowID, let z = zOrder[id] else { return nil }
            return (window, z)
        }
        if let best = onScreen.min(by: { $0.1 < $1.1 }) { return best.0 }
        return mru.first { $0.pid == record.pid } ?? candidates.first
    }

    // MARK: - AX 事件（已在主线程）

    func handleAXNotification(_ name: String, element: AXUIElement, pid: pid_t) {
        guard let record = apps[pid] else { return }
        switch name {
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            let mruGeneration = focusCoordinator.permitsObservedFocus(pid: pid) ? beginMRUEvent() : nil
            if let window = record.window(for: element) {
                guard let mruGeneration, isCurrentMRUEvent(mruGeneration) else { return }
                touch(window)
            } else {
                addWindow(element, to: record, thenTouch: mruGeneration != nil, mruGeneration: mruGeneration)
            }

        case kAXWindowCreatedNotification:
            // 创建不等于用户正在使用它：浏览器、Electron 与 IDE 都会在后台创建窗口。
            // 只登记；真正的 MRU 变动由 focused/main 或 app activation 事件确认。
            addWindow(element, to: record, thenTouch: false)

        case kAXUIElementDestroyedNotification:
            removeWindow(element, from: record)

        case kAXWindowMiniaturizedNotification:
            record.window(for: element)?.isMinimized = true
            onChange?()

        case kAXWindowDeminiaturizedNotification:
            if let window = record.window(for: element) {
                window.isMinimized = false
                // 程序也可以在后台恢复窗口，不能把“恢复”本身当成聚焦证据。
                // 若用户经 Dock 恢复，随后会收到 focused/main 或 app activation 事件。
                onChange?()
            }

        case kAXTitleChangedNotification:
            refreshTitle(element, in: record)

        case kAXApplicationHiddenNotification, kAXApplicationShownNotification:
            onChange?()

        default:
            break
        }
    }

    /// 新窗口需要读一次属性才能判断它是否算「真实窗口」，所以要去后台绕一圈
    private func addWindow(_ element: AXUIElement, to record: AppRecord, thenTouch: Bool,
                           mruGeneration: UInt64? = nil) {
        if let window = record.window(for: element) {
            let allowsTouch = mruGeneration.map { isCurrentMRUEvent($0) } ?? true
            if thenTouch && allowsTouch { touch(window) }
            return
        }
        let elementGeneration = record.beginElementDiscovery(element)
        AXWorker.shared.queue.async { [weak self] in
            let snapshot = AXWindowSnapshot.capture(element)
            SpaceProbe.refresh { [weak self] space in
                guard let self, self.apps[record.pid] === record,
                      record.isCurrentElementDiscovery(element, generation: elementGeneration) else { return }
                guard WindowFilter.accepts(snapshot),
                      WindowFilter.passesLevelCheck(snapshot.windowID, levels: space.result.levels) else { return }
                guard let window = self.mergeSnapshots([snapshot], into: record,
                                                       isFullEnumeration: false).first else { return }
                self.insertIfNeeded(window)
                ThumbnailStore.shared.prewarm(window.cgWindowID)
                let allowsTouch = mruGeneration.map { self.isCurrentMRUEvent($0) } ?? true
                if thenTouch && allowsTouch {
                    self.touch(window)
                } else {
                    self.onChange?()
                }
                if EdgeTabStore.isEdge(record.runningApp) {
                    EdgeTabStore.shared.scheduleSync(delay: .milliseconds(40))
                }
            }
        }
    }

    private func removeWindow(_ element: AXUIElement, from record: AppRecord) {
        guard let window = record.removeWindow(element) else { return }
        evict(window)
    }

    /// 只由“完整 AX 枚举 + 完整 WindowServer 存活快照”确认窗口已消失的路径调用。
    /// 这里移除所有 alias；单个 destroyed 通知只会走 `removeWindow(_:from:)`。
    private func removePhysicalWindow(_ window: AXWindow, from record: AppRecord) {
        guard let removed = record.removePhysicalWindow(window) else { return }
        evict(removed)
    }

    private func evict(_ window: AXWindow) {
        _ = reducer.evict(window)   // 误删时凭墓碑恢复原位
        ThumbnailStore.shared.invalidate(window.cgWindowID)
        if EdgeTabStore.isEdge(window.runningApp) {
            EdgeTabStore.shared.scheduleSync(delay: .milliseconds(40))
        }
        onChange?()
    }

    private func refreshTitle(_ element: AXUIElement, in record: AppRecord) {
        if EdgeTabStore.isEdge(record.runningApp) {
            // Edge 切换标签页会立刻触发窗口标题通知；即便两个标签同名也顺手同步一次激活标签。
            EdgeTabStore.shared.scheduleSync(delay: .milliseconds(20))
        }
        guard let window = record.window(for: element) else { return }
        AXWorker.shared.queue.async {
            let title = element.stringAttribute(kAXTitleAttribute) ?? ""
            DispatchQueue.main.async { [weak self] in
                guard let self, self.apps[record.pid] === record,
                      let current = record.window(for: element), current === window else { return }
                guard window.title != title else { return }
                window.title = title
                self.onChange?()
            }
        }
    }

    // MARK: - MRU 原语

    /// 把窗口提到 MRU 队首。幂等。面板显示期间被冻结。
    func touch(_ window: AXWindow) {
        logRestoration(reducer.touch(window, freezeOrdering: freezeOrdering), for: window)
        guard !freezeOrdering else { return }
        window.lastUsedTick = nextUsageTick()
        schedulePersist()
        onChange?()
    }

    // MARK: - 持久化

    private var persistTimer: Timer?

    /// 防抖保存：切换窗口可能连续触发多次 touch，没必要每次都写 UserDefaults
    private func schedulePersist() {
        persistTimer?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: false) { [weak self] _ in
            guard let self else { return }
            MRUStore.save(self.mru)
        }
        RunLoop.main.add(timer, forMode: .common)
        persistTimer = timer
    }

    /// 退出前立即落盘
    func persistNow() {
        persistTimer?.invalidate()
        persistTimer = nil
        guard started else { return }
        MRUStore.save(mru)
    }

    private func insertIfNeeded(_ window: AXWindow) {
        logRestoration(reducer.insertIfNeeded(window), for: window)
    }

    private func logRestoration(_ insertion: WindowReducer.Insertion, for window: AXWindow) {
        switch insertion {
        case .restored(let index):
            if window.lastUsedTick == 0, index + 1 < mru.count {
                window.lastUsedTick = mru[index + 1].lastUsedTick
            }
            Log.write("窗口 \(window.appName) — \(window.displayTitle) 重新出现，恢复 MRU 位次 \(index)")
        case .alreadyPresent, .appended:
            break
        }
    }

    /// 把 AX 快照合并进 app 的窗口表，并在 WindowServer 为同一物理窗口换号时撤销旧缩略图。
    /// 该细节留在 WindowStore：AppRecord 只维护 AX 身份，缩略图缓存不应反向渗入它的接口。
    private func mergeSnapshots(_ snapshots: [AXWindowSnapshot], into record: AppRecord,
                                isFullEnumeration: Bool) -> [AXWindow] {
        let previousIDs = Dictionary(uniqueKeysWithValues: record.allWindows().map {
            (ObjectIdentifier($0), $0.cgWindowID)
        })
        let merged = record.merge(snapshots, isFullEnumeration: isFullEnumeration)
        for window in merged {
            let key = ObjectIdentifier(window)
            let previousID: CGWindowID? = previousIDs[key] ?? nil
            guard previousID != window.cgWindowID else { continue }
            ThumbnailStore.shared.invalidate(previousID)
            // 新 ID 若恰好已被 WindowServer 复用，也宁可重抓，不能复用别的窗口的旧像素。
            ThumbnailStore.shared.invalidate(window.cgWindowID)
            Log.write("窗口号变化，清除缩略图缓存 \(window.appName) — \(window.displayTitle)"
                      + " \(previousID.map(String.init) ?? "—") -> \(window.cgWindowID.map(String.init) ?? "—")")
        }
        return merged
    }

    // MARK: - 异步对账代次

    /// AX 调用可能在超时预算外晚很久才返回。代次在主线程签发，晚到结果只能被丢弃，
    /// 不能用旧快照复活窗口、覆盖标题或累加缺席计数。
    private func beginReconciliation(for record: AppRecord) -> UInt64 {
        reducer.beginReconciliation(pid: record.pid)
    }

    private func isCurrentReconciliation(_ record: AppRecord, _ generation: UInt64) -> Bool {
        apps[record.pid] === record && reducer.isCurrentReconciliation(pid: record.pid, generation: generation)
    }

    private func beginMRUEvent() -> UInt64 {
        mruEventGeneration &+= 1
        return mruEventGeneration
    }

    private func isCurrentMRUEvent(_ generation: UInt64) -> Bool {
        mruEventGeneration == generation
    }

    // MARK: - 对账

    /// 重新枚举某个 app，补上漏掉的窗口、清掉已消失的窗口。
    /// AX 通知偶尔会丢，这是兜底。
    func reconcile(_ record: AppRecord) {
        let generation = beginReconciliation(for: record)
        SpaceProbe.refresh { [weak self] space in
            guard let self, self.isCurrentReconciliation(record, generation) else { return }
            let candidates = self.discoveryCandidates(for: record, live: space.liveWindowIDs)
            AXWorker.shared.queue.async { [weak self] in
                let snapshots = record.enumerateBlocking(candidates: candidates)
                DispatchQueue.main.async {
                    guard let self, self.isCurrentReconciliation(record, generation) else { return }
                    self.applySnapshots(snapshots, to: record, levels: space.result.levels,
                                        liveWindowIDs: space.liveWindowIDs[record.pid] ?? [],
                                        unknownWindowIDs: space.unknownWindowIDs[record.pid] ?? [],
                                        livenessComplete: space.livenessComplete)
                }
            }
        }
    }

    /// 该 app 名下 CGWindowList 看得到、模型却不认识的窗口 —— 交给枚举去暴力补发现。
    /// 主线程调用；限频逻辑在 `AppRecord.claimBruteForceSlot`。
    private func discoveryCandidates(for record: AppRecord, live: [pid_t: Set<CGWindowID>]) -> Set<CGWindowID> {
        guard let ids = live[record.pid] else { return [] }
        let unknown = ids.subtracting(record.knownWindowIDs)
        guard !unknown.isEmpty, record.claimBruteForceSlot() else { return [] }
        return unknown
    }

    /// 全量对账。只在面板隐藏时调用，避免列表在用户眼前变化。
    func reconcileAll() {
        guard started, !freezeOrdering else { return }

        // 退出通知不是可靠的唯一来源：应用可能在 SwiftAltTab 未运行时退出，
        // 或者通知在进程重启 / 多用户登录期间丢失。先用当前用户的运行应用快照
        // 反向清理陈旧 AppRecord，否则它们的窗口会永远留在 MRU 里。
        let activeApps = regularApps()
        let activePIDs = Set(activeApps.map(\.processIdentifier))
        for pid in Array(apps.keys) where !activePIDs.contains(pid) {
            Log.write("清理已退出应用 pid=\(pid)")
            unregisterApp(pid: pid)
        }

        for app in activeApps where apps[app.processIdentifier] == nil {
            registerApp(app)?.ensureObserving()
        }
        let records = Array(apps.values)
        let generations = Dictionary(uniqueKeysWithValues: records.map { ($0.pid, beginReconciliation(for: $0)) })
        SpaceProbe.refresh { [weak self] space in
            guard let self else { return }
            let tasks = records.compactMap { record -> (key: pid_t, work: () -> [AXWindowSnapshot]?)? in
                guard let generation = generations[record.pid], self.isCurrentReconciliation(record, generation)
                else { return nil }
                let candidates = self.discoveryCandidates(for: record, live: space.liveWindowIDs)
                return (key: record.pid, work: { record.enumerateBlocking(candidates: candidates) })
            }
            AXWorker.runConcurrently(tasks, budget: 0.35) { [weak self] results in
                guard let self else { return }
                // 对账用枚举当时的 CG 快照判「在别的 Space」，不重新探测：枚举与判定看到的应是同一个世界
                for (pid, snapshots) in results {
                    guard let record = self.apps[pid], let generation = generations[pid],
                          self.isCurrentReconciliation(record, generation) else { continue }
                    self.applySnapshots(snapshots, to: record, levels: space.result.levels,
                                        liveWindowIDs: space.liveWindowIDs[pid] ?? [],
                                        unknownWindowIDs: space.unknownWindowIDs[pid] ?? [],
                                        livenessComplete: space.livenessComplete)
                }
            }
        }
    }

    /// 用一轮枚举结果对账。`snapshots` 为 nil 表示**读取失败**，此时绝不能删任何窗口。
    ///
    /// 这里曾经有一个很隐蔽的 bug：`axWindows()` 对「应用确实没有窗口」和
    /// 「AX 超时 / 应用无响应」都返回空数组，于是一次超时就会把该应用的窗口全部删掉，
    /// 下一轮读取成功时再由 `insertIfNeeded` 加回来 —— 而它是**追加到 MRU 末尾**的。
    /// 表现就是「刚用过的窗口莫名其妙跑到了最后一个位置」，且因为依赖超时而呈间歇性。
    /// 重负载的 Electron 应用（跑 AI agent 的 Orca 之类）最容易触发。
    /// `levels` 与存活三态是同一轮后台 WindowServer 快照的两个面；调用方必须一起传入，
    /// 不允许在主线程为了补默认值重新探测。
    ///
    /// internal 而非 private：`--mrutest` 用手工快照直接喂这里做回归测试。
    func applySnapshots(_ snapshots: [AXWindowSnapshot]?, to record: AppRecord,
                        levels: [CGWindowID: Int] = [:], liveWindowIDs: Set<CGWindowID> = [],
                        unknownWindowIDs: Set<CGWindowID> = [], livenessComplete: Bool = true) {
        guard let snapshots else {
            Log.write("\(record.name) 的 AX 枚举读取失败，跳过本轮对账（保留现有窗口）")
            return
        }
        let kept = WindowFilter.apply(snapshots, levels: levels)
        let keptElements = Set(kept.map(\.element))
        let keptIDs = Set(kept.compactMap(\.windowID))

        // 即便读取成功，也容忍两轮缺席才删 —— AX 偶尔漏报，Electron 类应用重负载下
        // 还会连续几轮返回空列表。真正关闭窗口有 kAXUIElementDestroyed 通知走即时删除，
        // 不依赖这条路径；即便在这里误删，墓碑也能在窗口回归时恢复原位次。
        // `allWindows()` 会先复制别名表的值；removeWindow 可能改变别名表，
        // 因而不能直接遍历字典的 keys 视图。
        var missing = 0
        for window in record.allWindows() {
            let element = window.axElement
            // 按元素或按 CGWindowID 认定「本轮出现」—— 同一窗口可能以不相等的元素出现（见 AppRecord.merge）
            if keptElements.contains(element) || window.cgWindowID.map(keptIDs.contains) == true {
                _ = reducer.reconcilePresence(of: window, as: .present)
                continue
            }
            // 不在 AX 列表里、但 CGWindowList 仍看得到：它只是在别的 Space（kAXWindows 对此是盲的），
            // 不算缺席。这正是「全屏视频窗口时隐时现」的根因所在。
            if !livenessComplete {
                _ = reducer.reconcilePresence(of: window, as: .unknown)
                continue
            }
            if let wid = window.cgWindowID, liveWindowIDs.contains(wid) {
                _ = reducer.reconcilePresence(of: window, as: .present)
                continue
            }
            if let wid = window.cgWindowID, unknownWindowIDs.contains(wid) {
                _ = reducer.reconcilePresence(of: window, as: .unknown)
                continue
            }
            missing += 1
            if case let .evict(missingCount) = reducer.reconcilePresence(of: window, as: .absent) {
                Log.write("移除窗口 \(window.appName) — \(window.displayTitle)（连续 \(missingCount) 轮未出现）")
                removePhysicalWindow(window, from: record)
            }
        }
        // AX 与 CG 都看不到、却还持有的窗口：要么真关了但销毁通知丢了，要么无障碍实现在说谎，留日志取证
        if missing > 0 && kept.isEmpty {
            Log.write("\(record.name) 枚举成功但列表为空（\(missing) 窗 CG 也看不到）—— 按缺席计数")
        }
        var changed = false
        let merged = mergeSnapshots(kept, into: record, isFullEnumeration: true)
        record.pruneStaleAliases(afterSuccessfulEnumeration: kept)
        for window in merged where !mru.contains(where: { $0 === window }) {
            insertIfNeeded(window)
            changed = true
        }
        if changed { onChange?() }
    }

    // MARK: - 快照（供面板消费）

    /// 面板呼出时调用。必须快 —— 它跑在 CGEventTap 的回调线程上，
    /// 超过 1 秒会导致 event tap 被系统禁用。这里只读缓存，同时异步刷新下一次的物理状态。
    func snapshotForSwitcher() -> [AXWindow] {
        refreshDisplayStates(SpaceProbe.cached())
        SpaceProbe.refresh { [weak self] snapshot in self?.refreshDisplayStates(snapshot.result) }
        return deduplicated(mru)
    }

    /// 返回指定 Dock 应用图标名下当前打开的全部窗口（按窗口号升序稳定并列，避免每次点击切换后左右位置跳动）。
    /// 主线程调用；只读内存模型与 Space 缓存，不阻塞主线程。
    func windowsForDockPreview(icon: DockIconIdentity,
                               triggerSpaceRefresh: Bool) -> (windows: [AXWindow], activeWindowID: CGWindowID?) {
        guard started else { return ([], nil) }
        let cachedSpace = SpaceProbe.cached()
        for window in mru {
            window.isOnCurrentSpace = window.cgWindowID.map { cachedSpace.onScreenIDs.contains($0) } ?? true
        }
        if triggerSpaceRefresh {
            SpaceProbe.refresh { [weak self] snapshot in self?.refreshDisplayStates(snapshot.result) }
        }

        let descriptors = apps.values.map { record -> DockAppMatcher.AppDescriptor in
            let app = record.runningApp
            let url = app.bundleURL
            return DockAppMatcher.AppDescriptor(
                pid: record.pid,
                standardizedPath: url?.standardizedFileURL.path,
                resolvedPath: url?.resolvingSymlinksInPath().standardizedFileURL.path,
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName
            )
        }

        let matchedPIDs = Set(DockAppMatcher.matchingPIDs(for: icon, in: descriptors))
        guard !matchedPIDs.isEmpty else { return ([], nil) }

        let appWindowsInMRU = deduplicated(mru).filter { matchedPIDs.contains($0.pid) }
        guard !appWindowsInMRU.isEmpty else { return ([], nil) }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let activeWindowID: CGWindowID?
        if let frontPID, matchedPIDs.contains(frontPID) {
            activeWindowID = appWindowsInMRU.first {
                $0.pid == frontPID && !$0.isMinimized && !$0.runningApp.isHidden && $0.isOnCurrentSpace
            }?.cgWindowID
        } else {
            activeWindowID = nil
        }

        // Windows 任务栏多窗口并列保持稳定的创建顺序（WindowServer 的 CGWindowID 单调递增）；
        // 缺少 CGWindowID 的极少数窗口保持原有相对次序排在末尾。
        let ordered = appWindowsInMRU.enumerated().sorted { lhs, rhs in
            if lhs.element.pid != rhs.element.pid {
                return lhs.element.pid < rhs.element.pid
            }
            switch (lhs.element.cgWindowID, rhs.element.cgWindowID) {
            case let (l?, r?):
                return l != r ? (l < r) : (lhs.offset < rhs.offset)
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.offset < rhs.offset
            }
        }.map(\.element)

        return (ordered, activeWindowID)
    }

    /// 兜底去重：同一个 CGWindowID 只保留 MRU 里最靠前的那一条。
    ///
    /// 正常情况下不该出现重复——窗口身份是 AXUIElement，一个窗口只会有一个 AXWindow。
    /// 但只要出现（AX 漏发销毁通知导致陈旧条目残留、系统回收并复用了 CGWindowID 等），
    /// 用户就会看到两张缩略图完全相同、标题却不一样的卡片。
    /// 这里做最后一道防线，并打日志留证据。
    private func deduplicated(_ windows: [AXWindow]) -> [AXWindow] {
        var seen = Set<CGWindowID>()
        var result: [AXWindow] = []
        result.reserveCapacity(windows.count)
        for window in windows {
            guard let id = window.cgWindowID else { result.append(window); continue }
            if seen.insert(id).inserted {
                result.append(window)
            } else {
                Log.write("丢弃重复窗口 wid=\(id) pid=\(window.pid) 标题=\(window.displayTitle)")
            }
        }
        return result
    }

    private func refreshSpaceSnapshot() {
        refreshDisplayStates(SpaceProbe.cached())
        SpaceProbe.refresh { [weak self] snapshot in self?.refreshDisplayStates(snapshot.result) }
    }

    private func refreshDisplayStates(_ result: SpaceProbe.Result) {
        for window in mru {
            window.isOnCurrentSpace = window.cgWindowID.map { result.onScreenIDs.contains($0) } ?? true
        }
        onChange?()
    }

    // MARK: - 调试：导出运行中实例的 MRU

    /// 把当前 MRU 顺序写成文本，用于排查「顺序不符合预期」这类只在运行期出现的问题。
    func dumpMRU() -> String {
        var lines = ["=== 当前 MRU 顺序（0 = 最近使用）==="]
        for (i, w) in mru.enumerated() {
            let state: String
            switch w.displayState {
            case .visible:    state = "可见"
            case .minimized:  state = "最小化"
            case .appHidden:  state = "已隐藏"
            case .otherSpace: state = "其他空间"
            case .fullscreen: state = "全屏"
            }
            lines.append(String(format: "%2d  %-10@ pid=%-6d wid=%-7@ %@ — %@",
                                i, state as NSString, w.pid,
                                (w.cgWindowID.map(String.init) ?? "—") as NSString,
                                w.appName, w.displayTitle))
        }
        let expanded = EdgeTabStore.shared.expandForSwitcher(windows: deduplicated(mru))
        if expanded.contains(where: { if case .edgeTab = $0 { return true } else { return false } }) {
            lines.append("\n=== 面板展开顺序（含 Edge 最近标签页）===")
            for (i, item) in expanded.enumerated() {
                switch item {
                case .window(let w):
                    lines.append(String(format: "%2d  [窗口]     %@ — %@", i, w.appName, w.displayTitle))
                case .edgeTab(let tab):
                    let tag = tab.target.isActiveInWindow ? "[激活Tab]" : "[后台Tab]"
                    lines.append(String(format: "%2d  %-10@ %@ — %@", i, tag as NSString, tab.window.appName, tab.target.title))
                }
            }
        }
        lines.append("前台应用：\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
        return lines.joined(separator: "\n")
    }

    // MARK: - 激活目标窗口

    /// 精确激活一个窗口。每次调用都会使较早的异步 AX 操作过期。
    func activate(_ window: AXWindow) {
        guard mru.contains(where: { $0 === window }) else {
            Log.write("忽略已失效的切换目标 \(window.appName) — \(window.displayTitle)")
            return
        }
        _ = beginMRUEvent()   // 先使所有较早的 app-activation 枚举失去重排资格
        executeFocus(focusCoordinator.begin(target: window))
    }

    /// 只有 `FocusCoordinator` 发出的最新 intent 可以继续执行。AX 调用本身无法取消，
    /// 所以每个 IPC 之后都重查；若一个过期调用已改过屏幕，就由 coordinator 重申最新选择。
    private func executeFocus(_ intent: FocusCoordinator.Intent) {
        guard focusCoordinator.prepareAttempt(intent) else { return }
        let target = intent.target
        let app = target.runningApp
        var changedScreen = false

        if app.isHidden {
            app.unhide()
            changedScreen = true
        }
        guard focusCoordinator.isCurrent(intent) else {
            finishFocus(intent, changedScreen: changedScreen)
            return
        }

        let activated = app.activate(options: [.activateIgnoringOtherApps])
        changedScreen = true // 即使返回 false，前台进程请求也可能已在 WindowServer 排队
        Log.write("开始激活 \(target.appName) — \(target.displayTitle)，app.activate=\(activated)")

        AXWorker.shared.queue.async { [weak self] in
            guard let self else { return }
            var didChangeScreen = changedScreen
            func finish() {
                DispatchQueue.main.async { [weak self] in
                    self?.finishFocus(intent, changedScreen: didChangeScreen)
                }
            }
            guard self.focusCoordinator.isCurrent(intent) else { finish(); return }

            // `target` 在 begin 时已冻结；这里不能触碰 AXWindow 的任何可变字段。
            let element = target.element
            let axApp = AXUIElementCreateApplication(target.pid)
            axApp.setMessagingTimeout(0.25)

            let wasMinimized = element.boolAttribute(kAXMinimizedAttribute) == true
            guard self.focusCoordinator.isCurrent(intent) else { finish(); return }
            if wasMinimized {
                didChangeScreen = element.setAttribute(kAXMinimizedAttribute, false) || didChangeScreen
            }
            guard self.focusCoordinator.isCurrent(intent) else { finish(); return }

            let appMain = axApp.setAttribute(kAXMainWindowAttribute, element)
            didChangeScreen = appMain || didChangeScreen
            guard self.focusCoordinator.isCurrent(intent) else { finish(); return }
            let appFocused = axApp.setAttribute(kAXFocusedWindowAttribute, element)
            didChangeScreen = appFocused || didChangeScreen
            guard self.focusCoordinator.isCurrent(intent) else { finish(); return }
            let main = element.setAttribute(kAXMainAttribute, true)
            didChangeScreen = main || didChangeScreen
            guard self.focusCoordinator.isCurrent(intent) else { finish(); return }
            let focused = element.setAttribute(kAXFocusedAttribute, true)
            didChangeScreen = focused || didChangeScreen
            guard self.focusCoordinator.isCurrent(intent) else { finish(); return }
            let raised = element.perform(kAXRaiseAction)
            didChangeScreen = raised || didChangeScreen

            Log.write("完成 AX 激活 \(target.appName) — \(target.displayTitle)："
                      + "unminimized=\(wasMinimized), appMain=\(appMain), appFocused=\(appFocused), "
                      + "main=\(main), focused=\(focused), raised=\(raised)")
            finish()
        }
    }

    /// 回到主线程后才可以操作 `NSRunningApplication` 与 MRU。过期操作不能 touch 旧窗口。
    private func finishFocus(_ intent: FocusCoordinator.Intent, changedScreen: Bool) {
        if focusCoordinator.isCurrent(intent) {
            let reactivated = intent.target.runningApp.activate(options: [.activateIgnoringOtherApps])
            Log.write("完成激活 \(intent.target.appName) — \(intent.target.displayTitle)，reactivate=\(reactivated)")
            guard focusCoordinator.isCurrent(intent) else { return }
            focusCoordinator.settle(intent)
            // focus 的 AX IPC 可能很慢；等待期间目标若已销毁或被可信对账删除，不能再由完成回调
            // `touch()` 插回 MRU，否则会制造已经关掉的幽灵窗口。
            guard mru.contains(where: { $0 === intent.sourceWindow }) else {
                Log.write("激活完成时目标已失效，跳过 MRU 更新 \(intent.target.appName) — \(intent.target.displayTitle)")
                return
            }
            _ = beginMRUEvent()
            touch(intent.sourceWindow)
            return
        }
        guard changedScreen, let repair = focusCoordinator.repairAfterStaleScreenMutation(intent) else { return }
        Log.write("过期窗口激活已触及屏幕，重申最新目标 \(repair.target.appName) — \(repair.target.displayTitle)")
        executeFocus(repair)
    }
}
