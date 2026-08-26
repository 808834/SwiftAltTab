import AppKit
import ApplicationServices

/// MRU（最近使用顺序）的唯一真相源。
///
/// **全部状态主线程限定**：AX 回调、NSWorkspace 通知都先 hop 到主线程再改这里。
/// AX 的同步调用一律丢到 `AXWorker` 队列，主线程只做状态更新。
final class WindowStore {
    static let shared = WindowStore()

    /// MRU 有序列表：index 0 = 最近使用（通常就是当前前台窗口）
    private(set) var mru: [AXWindow] = []
    private var index: [AXUIElement: AXWindow] = [:]
    private var apps: [pid_t: AppRecord] = [:]

    /// 面板显示期间冻结排序。否则自身的切换动作会实时重排列表，导致光标跳动。
    var freezeOrdering = false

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

    // MARK: - Bootstrap

    /// 冷启动时没有历史 MRU。用 `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` 的
    /// z-order（前到后）近似 —— 这与「最近使用」高度相关，是最好的冷启动估计。
    private func bootstrap() {
        for app in regularApps() { registerApp(app) }

        let records = Array(apps.values)
        let live = SpaceProbe.liveWindowIDs()
        let tasks = records.map { record -> (key: pid_t, work: () -> [AXWindowSnapshot]?) in
            let candidates = self.discoveryCandidates(for: record, live: live)
            return (key: record.pid, work: { record.enumerateBlocking(candidates: candidates) })
        }
        AXWorker.runConcurrently(tasks, budget: 2.0) { [weak self] results in
            guard let self else { return }
            let probe = SpaceProbe.probe()
            for (pid, snapshots) in results {
                guard let record = self.apps[pid], let snapshots else { continue }
                let kept = WindowFilter.apply(snapshots, levels: probe.levels)
                for window in record.merge(kept) { self.insertIfNeeded(window) }
            }
            self.sortForBootstrap(probe)
            self.refreshDisplayStates(probe)
            // bootstrap 完成后才开始订阅，避免枚举期间到达的事件打乱初始顺序
            for record in self.apps.values { record.startObserving() }
            Log.write("窗口模型就绪，\(self.apps.count) 个应用 / \(self.mru.count) 个窗口")
            self.onChange?()
        }
    }

    /// 冷启动排序：优先沿用上次退出前保存的 MRU 顺序，其次才用窗口层级猜。
    ///
    /// 注意用 `enumerated()` 带上原始下标做次级比较键 —— Swift 的 sort 不保证稳定，
    /// 名次相同的窗口（例如一堆都排在末尾的最小化窗口）每次启动都会被打乱成随机顺序。
    private func sortForBootstrap(_ probe: SpaceProbe.Result) {
        let ranks = MRUStore.loadRanks()
        let ranked = mru.enumerated().map { index, window in
            (window: window,
             rank: MRUStore.bootstrapRank(for: window, ranks: ranks,
                                          zOrder: probe.zOrder, fallbackIndex: index),
             index: index)
        }
        mru = ranked
            .sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index < $1.index }
            .map(\.window)

        // 无论历史顺序如何，当前前台窗口一定是「最近使用」的那个
        if let front = NSWorkspace.shared.frontmostApplication,
           let record = apps[front.processIdentifier] {
            AXWorker.shared.queue.async { [weak self] in
                let focused = record.focusedWindowBlocking()
                DispatchQueue.main.async {
                    guard let self, let focused, let window = self.index[focused] else { return }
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
        if let existing = apps[pid] { return existing }
        let record = AppRecord(runningApp: app)
        apps[pid] = record
        return record
    }

    private func unregisterApp(pid: pid_t) {
        guard let record = apps.removeValue(forKey: pid) else { return }
        record.stopObserving()
        // 先从 mru / index 摘掉，再让 AppRecord 释放
        for window in record.allWindows() {
            index.removeValue(forKey: window.axElement)
            ThumbnailStore.shared.invalidate(window.cgWindowID)
        }
        mru.removeAll { $0.pid == pid }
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
            record.startObserving()
            self?.reconcile(record)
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
                self?.refreshDisplayStates()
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
        if !record.isObserving { record.startObserving() }

        let candidates = discoveryCandidates(for: record, live: SpaceProbe.liveWindowIDs())
        AXWorker.shared.queue.async { [weak self] in
            let focused = record.focusedWindowBlocking()
            let snapshots = record.enumerateBlocking(candidates: candidates)
            DispatchQueue.main.async {
                guard let self else { return }
                self.applySnapshots(snapshots, to: record)

                // 关键：不能只认 kAXFocusedWindow。实测它对相当多应用读不出来，
                // 而一旦读不到就什么都不做，该应用的窗口便永远停在 bootstrap 时的位置——
                // 对最小化/其他空间的窗口来说那就是**列表末尾**，
                // 表现为「刚从前台切走的应用反而排在最后」。
                if let focused, let window = self.index[focused] {
                    self.touch(window)
                } else if let window = self.likelyActiveWindow(of: record) {
                    self.touch(window)
                }
            }
        }
    }

    /// 回退：在该应用的窗口里挑「最像用户正在用的那个」。
    /// 优先当前空间上未最小化、且窗口层级最靠前的；都没有则取该应用在 MRU 里最靠前的。
    private func likelyActiveWindow(of record: AppRecord) -> AXWindow? {
        let candidates = record.allWindows()
        guard !candidates.isEmpty else { return nil }
        let zOrder = SpaceProbe.probe().zOrder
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
            if let window = record.window(for: element) { touch(window) }
            else { addWindow(element, to: record, thenTouch: true) }

        case kAXWindowCreatedNotification:
            addWindow(element, to: record, thenTouch: true)

        case kAXUIElementDestroyedNotification:
            removeWindow(element, from: record)

        case kAXWindowMiniaturizedNotification:
            record.window(for: element)?.isMinimized = true
            onChange?()

        case kAXWindowDeminiaturizedNotification:
            if let window = record.window(for: element) {
                window.isMinimized = false
                touch(window)          // 恢复即视为使用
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
    private func addWindow(_ element: AXUIElement, to record: AppRecord, thenTouch: Bool) {
        guard index[element] == nil else {
            if thenTouch, let window = index[element] { touch(window) }
            return
        }
        AXWorker.shared.queue.async { [weak self] in
            let snapshot = AXWindowSnapshot.capture(element)
            DispatchQueue.main.async {
                guard let self else { return }
                let levels = SpaceProbe.probe().levels
                guard WindowFilter.accepts(snapshot),
                      WindowFilter.passesLevelCheck(snapshot.windowID, levels: levels) else { return }
                guard let window = record.merge([snapshot]).first else { return }
                self.insertIfNeeded(window)
                if thenTouch { self.touch(window) } else { self.onChange?() }
            }
        }
    }

    private func removeWindow(_ element: AXUIElement, from record: AppRecord) {
        guard let window = record.removeWindow(element) else { return }
        index.removeValue(forKey: element)
        if let i = mru.firstIndex(where: { $0 === window }) {
            saveTombstone(window, mruIndex: i)   // 误删时凭它恢复原位
            mru.remove(at: i)
        }
        ThumbnailStore.shared.invalidate(window.cgWindowID)
        onChange?()
    }

    private func refreshTitle(_ element: AXUIElement, in record: AppRecord) {
        guard let window = record.window(for: element) else { return }
        AXWorker.shared.queue.async {
            let title = element.stringAttribute(kAXTitleAttribute) ?? ""
            DispatchQueue.main.async { [weak self] in
                guard window.title != title else { return }
                window.title = title
                self?.onChange?()
            }
        }
    }

    // MARK: - MRU 原语

    /// 把窗口提到 MRU 队首。幂等。面板显示期间被冻结。
    func touch(_ window: AXWindow) {
        insertIfNeeded(window)
        guard !freezeOrdering else { return }
        if let i = mru.firstIndex(where: { $0 === window }) {
            guard i != 0 else { onChange?(); return }
            mru.remove(at: i)
        }
        mru.insert(window, at: 0)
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
        guard index[window.axElement] == nil else { return }
        index[window.axElement] = window
        // 有墓碑 = 这是被误删后重新出现的窗口，恢复原位次；否则追加到末尾。
        // 面板冻结期间不恢复（保持现行为：追加），墓碑留给下次机会。
        if !freezeOrdering, let at = consumeTombstone(for: window) {
            let clamped = min(at, mru.count)
            mru.insert(window, at: clamped)
            Log.write("窗口 \(window.appName) — \(window.displayTitle) 重新出现，恢复 MRU 位次 \(clamped)")
        } else {
            mru.append(window)
        }
    }

    // MARK: - 移除位次墓碑

    /// 窗口被移除时记住它当时的 MRU 位次。
    ///
    /// 背景：自带无障碍实现的应用（Electron 的 Orca / Edge、JVM 的 IDEA）在重负载下
    /// 会**快速返回错误答案**——瞬时空窗口列表、元素失效——而不是像原生应用那样慢速超时。
    /// 慢速超时会被 nil 判定和 0.35s 预算拦住（安全跳过），快速错误答案却能通过
    /// missCount 通道把活窗口删掉；窗口再出现时被追加到 MRU 末尾，
    /// 表现为「刚用过的窗口跑到最后」。墓碑让这种误删在窗口回归时恢复原位，
    /// 对所有抖动子模式（空列表 / 元素失效 / AXUIElement 重建）都免疫。
    ///
    /// 键用 pid + CGWindowID（跨 AXUIElement 重建仍稳定）；取不到 wid 时退回 pid + 标题。
    private struct Tombstone {
        let mruIndex: Int
        let savedAt: Date
    }
    private var tombstones: [String: Tombstone] = [:]
    private static let tombstoneTTL: TimeInterval = 600

    private func tombstoneKey(_ window: AXWindow) -> String {
        if let wid = window.cgWindowID { return "\(window.pid)#\(wid)" }
        return "\(window.pid)#t:\(window.title)"
    }

    private func saveTombstone(_ window: AXWindow, mruIndex: Int) {
        // 顺手清掉过期条目，字典不会无限膨胀
        let now = Date()
        tombstones = tombstones.filter { now.timeIntervalSince($0.value.savedAt) < Self.tombstoneTTL }
        tombstones[tombstoneKey(window)] = Tombstone(mruIndex: mruIndex, savedAt: now)
    }

    private func consumeTombstone(for window: AXWindow) -> Int? {
        guard let tomb = tombstones.removeValue(forKey: tombstoneKey(window)),
              Date().timeIntervalSince(tomb.savedAt) < Self.tombstoneTTL else { return nil }
        return tomb.mruIndex
    }

    // MARK: - 对账

    /// 重新枚举某个 app，补上漏掉的窗口、清掉已消失的窗口。
    /// AX 通知偶尔会丢，这是兜底。
    func reconcile(_ record: AppRecord) {
        let candidates = discoveryCandidates(for: record, live: SpaceProbe.liveWindowIDs())
        AXWorker.shared.queue.async { [weak self] in
            let snapshots = record.enumerateBlocking(candidates: candidates)
            DispatchQueue.main.async { self?.applySnapshots(snapshots, to: record) }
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
        for app in regularApps() where apps[app.processIdentifier] == nil {
            registerApp(app)?.startObserving()
        }
        let records = Array(apps.values)
        let live = SpaceProbe.liveWindowIDs()
        let tasks = records.map { record -> (key: pid_t, work: () -> [AXWindowSnapshot]?) in
            let candidates = self.discoveryCandidates(for: record, live: live)
            return (key: record.pid, work: { record.enumerateBlocking(candidates: candidates) })
        }
        AXWorker.runConcurrently(tasks, budget: 0.35) { [weak self] results in
            guard let self else { return }
            // 对账用枚举当时的 CG 快照判「在别的 Space」，不重新探测：枚举与判定看到的应是同一个世界
            for (pid, snapshots) in results {
                guard let record = self.apps[pid] else { continue }
                self.applySnapshots(snapshots, to: record, liveWindowIDs: live[pid] ?? [])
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
    /// `liveWindowIDs`：CGWindowList 此刻看得到的该 app 的窗口（跨 Space）。
    /// 传 nil 则现场探测；批量对账时由调用方探测一次传入。
    ///
    /// internal 而非 private：`--mrutest` 用手工快照直接喂这里做回归测试。
    func applySnapshots(_ snapshots: [AXWindowSnapshot]?, to record: AppRecord,
                        liveWindowIDs: Set<CGWindowID>? = nil) {
        guard let snapshots else {
            Log.write("\(record.name) 的 AX 枚举读取失败，跳过本轮对账（保留现有窗口）")
            return
        }
        let levels = SpaceProbe.probe().levels
        let kept = WindowFilter.apply(snapshots, levels: levels)
        let keptElements = Set(kept.map(\.element))
        let keptIDs = Set(kept.compactMap(\.windowID))
        let live = liveWindowIDs ?? (SpaceProbe.liveWindowIDs()[record.pid] ?? [])

        // 即便读取成功，也容忍两轮缺席才删 —— AX 偶尔漏报，Electron 类应用重负载下
        // 还会连续几轮返回空列表。真正关闭窗口有 kAXUIElementDestroyed 通知走即时删除，
        // 不依赖这条路径；即便在这里误删，墓碑也能在窗口回归时恢复原位次。
        // 注意先把 keys 拷成数组：removeWindow 会改 record.windows，
        // 直接遍历 keys 视图就是边迭代边修改字典。
        var missing = 0
        for element in Array(record.windows.keys) {
            guard let window = record.window(for: element) else { continue }
            // 按元素或按 CGWindowID 认定「本轮出现」—— 同一窗口可能以不相等的元素出现（见 AppRecord.merge）
            if keptElements.contains(element) || window.cgWindowID.map(keptIDs.contains) == true {
                window.missCount = 0
                continue
            }
            // 不在 AX 列表里、但 CGWindowList 仍看得到：它只是在别的 Space（kAXWindows 对此是盲的），
            // 不算缺席。这正是「全屏视频窗口时隐时现」的根因所在。
            if let wid = window.cgWindowID, live.contains(wid) { continue }
            missing += 1
            window.missCount += 1
            if window.missCount >= 3 {
                Log.write("移除窗口 \(window.appName) — \(window.displayTitle)（连续 \(window.missCount) 轮未出现）")
                removeWindow(element, from: record)
            }
        }
        // AX 与 CG 都看不到、却还持有的窗口：要么真关了但销毁通知丢了，要么无障碍实现在说谎，留日志取证
        if missing > 0 && kept.isEmpty {
            Log.write("\(record.name) 枚举成功但列表为空（\(missing) 窗 CG 也看不到）—— 按缺席计数")
        }
        var changed = false
        for window in record.merge(kept) where index[window.axElement] == nil {
            insertIfNeeded(window)
            changed = true
        }
        if changed { onChange?() }
    }

    // MARK: - 快照（供面板消费）

    /// 面板呼出时调用。必须快 —— 它跑在 CGEventTap 的回调线程上，
    /// 超过 1 秒会导致 event tap 被系统禁用。这里只做一次 CGWindowList 查询，没有 AX 调用。
    func snapshotForSwitcher() -> [AXWindow] {
        refreshDisplayStates()
        return deduplicated(mru)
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

    private func refreshDisplayStates(_ probe: SpaceProbe.Result? = nil) {
        let result = probe ?? SpaceProbe.probe()
        for window in mru {
            window.isOnCurrentSpace = window.cgWindowID.map { result.onScreenIDs.contains($0) } ?? true
        }
        if probe == nil { onChange?() }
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
        lines.append("前台应用：\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
        return lines.joined(separator: "\n")
    }

    // MARK: - 激活目标窗口

    /// 精确激活一个窗口。
    ///
    /// 顺序很重要，旧实现三处都错了：
    /// - 用标题字符串匹配 AX 窗口（标题为空时永远匹配不上）
    /// - 先 `app.activate` 再 `AXRaise`（顺序反了）
    /// - 带 `.activateAllWindows`（会把该 app 所有窗口一起抬前，抵消掉针对性 raise）
    func activate(_ window: AXWindow) {
        let element = window.axElement
        let app = window.runningApp

        // 隐藏状态下 AX 属性可能读不到，先取消隐藏
        if app.isHidden { app.unhide() }

        AXWorker.shared.queue.async { [weak self] in
            // AXRaise 对最小化窗口无效，必须先还原。
            // 用 setAttribute(kAXMinimized, false) 而不是 PerformAction("AXUnminimize")——
            // 后者不是公开 action，很多 app 根本不实现。
            if element.boolAttribute(kAXMinimizedAttribute) == true {
                element.setAttribute(kAXMinimizedAttribute, false)
            }
            // 告诉 app「这才是主窗口」，否则 activate 时 app 会把它自己记的 key window 顶上来
            element.setAttribute(kAXMainAttribute, true)
            element.setAttribute(kAXFocusedAttribute, true)
            element.perform(kAXRaiseAction)

            DispatchQueue.main.async {
                app.activate(options: [.activateIgnoringOtherApps])
                // 乐观更新 MRU；随后到达的 AX focus 事件会做同样的 touch（幂等）
                self?.touch(window)
            }
        }
    }
}
