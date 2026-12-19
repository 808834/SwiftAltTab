import AppKit
import ApplicationServices

/// 单个 app 的 AX 上下文：app 元素 + 一个共享的 AXObserver + 该 app 的窗口集合。
///
/// 线程约定：窗口别名表只在主线程读写；`enumerateBlocking()` 只在 AXWorker 队列上调用。
final class AppRecord {
    let pid: pid_t
    let runningApp: NSRunningApplication
    let axApp: AXUIElement

    private var observer: AXObserver?

    /// 一条通知订阅的精确身份。AX 对“同一个物理窗口的别名元素”会分别发通知，
    /// 所以健康状态也必须按 element + notification 记录。
    private struct Subscription: Hashable {
        let element: AXUIElement
        let notification: String
    }

    /// 只有 `AXObserverAddNotification` 真正成功后才会进入这里。
    private var registeredSubscriptions = Set<Subscription>()
    /// 明确不支持的通知不会重试，避免每轮对账都向同一个应用发送无意义 IPC。
    private var unsupportedSubscriptions = Set<Subscription>()
    private var subscriptionRetryAttempts: [Subscription: Int] = [:]
    private var pendingSubscriptionRetries = Set<Subscription>()
    /// AXObserverAddNotification 已投递到 AXWorker、尚未返回的请求；它不是“已订阅”。
    private var subscriptionRequestsInFlight = Set<Subscription>()
    private var observerCreationRetryPending = false
    /// stop / 重建 observer 时递增，令旧的延迟重试自然失效。
    private var observerGeneration: UInt64 = 0

    /// AX element → 物理窗口。一个 wid 在远程 token 与普通 AX 枚举下可能得到不相等的 element，
    /// 所以这里是别名表，不是“一元素一窗口”的所有权表。
    private var windows: [AXUIElement: AXWindow] = [:]
    private var aliasesByWindow: [ObjectIdentifier: Set<AXUIElement>] = [:]
    /// 只对“本轮也看见该物理窗口”的别名计数。其他 Space 中缺席的窗口不能据此清理。
    private var aliasMissCounts: [AXUIElement: Int] = [:]
    /// 窗口创建/聚焦事件会异步抓属性；destroy 必须能使在途抓取失效，防止晚到快照复活幽灵窗口。
    private var elementGenerations: [AXUIElement: UInt64] = [:]
    private var nextElementGeneration: UInt64 = 0

    var name: String { runningApp.localizedName ?? "?" }

    /// PID 不是跨进程的身份；退出通知漏掉后，系统可以把同一个 PID 分给另一个新进程。
    /// WindowStore 必须据此丢弃旧 AX observer 与窗口，不能把它们嫁接到新进程上。
    func representsSameProcess(as app: NSRunningApplication) -> Bool {
        pid == app.processIdentifier
            && runningApp.bundleIdentifier == app.bundleIdentifier
            && runningApp.executableURL == app.executableURL
            && runningApp.launchDate == app.launchDate
    }

    /// 注册在 **app 元素** 上的通知
    private static let appNotifications = [
        kAXWindowCreatedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXApplicationHiddenNotification,
        kAXApplicationShownNotification,
    ]

    /// 注册在 **每个窗口元素** 上的通知（共用 app 的 observer）
    private static let windowNotifications = [
        kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXTitleChangedNotification,
    ]

    init(runningApp: NSRunningApplication) {
        self.pid = runningApp.processIdentifier
        self.runningApp = runningApp
        self.axApp = AXUIElementCreateApplication(runningApp.processIdentifier)
        // 关键：立刻收紧超时。系统默认 6 秒，实测无响应的 app 能让单次 AX 调用阻塞两分钟以上。
        axApp.setMessagingTimeout(0.25)
    }

    // MARK: - 枚举（AXWorker 队列）

    /// 同步枚举该 app 的全部 AX 窗口。**只在 AXWorker 队列上调用。**
    /// 返回 nil 表示读取失败（超时 / 无响应），调用方必须据此跳过删除逻辑。
    ///
    /// `candidates`：CGWindowList 里属于该 app、但模型还不认识的 CGWindowID。
    /// `kAXWindows` 对其他 Space 上的窗口是盲的 —— 这些 wid 若没出现在列表里，
    /// 就用远程 token 暴力枚举把它们的 AX 元素找出来（由 `SpaceProbe` 的后台快照提供）。
    /// 暴力枚举失败不影响正常列表的返回，只是补发现落空、下次再试。
    func enumerateBlocking(candidates: Set<CGWindowID> = []) -> [AXWindowSnapshot]? {
        guard let listed = axApp.axWindows() else { return nil }
        var snapshots = listed.map { AXWindowSnapshot.capture($0) }
        var coveredIDs = Set(snapshots.compactMap(\.windowID))
        let uncovered = candidates.subtracting(coveredIDs)
        guard !uncovered.isEmpty, let extra = AXUIElement.windowsByBruteForce(pid: pid) else { return snapshots }
        for element in extra where !listed.contains(element) {
            // 只认候选里的 wid：暴力枚举会把工具面板之类也翻出来，交给 WindowFilter 前先别扩大范围
            guard let wid = element.cgWindowID, uncovered.contains(wid), coveredIDs.insert(wid).inserted
            else { continue }
            snapshots.append(AXWindowSnapshot.capture(element, viaBruteForce: true))
        }
        return snapshots
    }

    /// 限频：候选里常有永远不会变成真实窗口的隐藏窗口（实测 500×500 的辅助窗），
    /// 没必要每轮对账都为它们扫 8192 个 ID。每个 app 最多每 20 秒暴力枚举一次。**主线程调用。**
    private var lastBruteForceAt: Date?
    func claimBruteForceSlot(minInterval: TimeInterval = 20) -> Bool {
        let now = Date()
        if let last = lastBruteForceAt, now.timeIntervalSince(last) < minInterval { return false }
        lastBruteForceAt = now
        return true
    }

    /// 模型已认识的 CGWindowID。**主线程调用。**
    var knownWindowIDs: Set<CGWindowID> { Set(allWindows().compactMap(\.cgWindowID)) }

    /// 读取当前聚焦的窗口元素。**只在 AXWorker 队列上调用。**
    ///
    /// 实测不少应用读不到这个属性（iTerm2 / Telegram / DataGrip / Lightroom /
    /// Activity Monitor 都是），所以调用方必须准备好回退，不能假定它一定有值。
    func focusedWindowBlocking() -> AXUIElement? {
        axApp.elementAttribute(kAXFocusedWindowAttribute)
            ?? axApp.elementAttribute(kAXMainWindowAttribute)
    }

    // MARK: - 窗口集合（主线程）

    /// 新增或更新窗口，返回本轮观察到的物理窗口。只有完整枚举能判断旧 AX 元素是否已被替换。
    @discardableResult
    func merge(_ snapshots: [AXWindowSnapshot], isFullEnumeration: Bool) -> [AXWindow] {
        let replacements = isFullEnumeration ? noIDReplacements(in: snapshots) : [:]
        var alive: [AXWindow] = []
        var seen = Set<ObjectIdentifier>()
        func append(_ window: AXWindow) {
            guard seen.insert(ObjectIdentifier(window)).inserted else { return }
            alive.append(window)
        }
        for snapshot in snapshots {
            if let existing = windows[snapshot.element] {
                existing.apply(snapshot)
                existing.adopt(snapshot.element)
                append(existing)
            } else if let wid = snapshot.windowID,
                      let twin = allWindows().first(where: { $0.cgWindowID == wid }) {
                // 同一个 CGWindowID 出现在另一个**不相等**的 AX 元素下（实测 WeChat：
                // 暴力枚举拿到的元素与 kAXWindows 列出的不相等）。视作同一个窗口，不建第二条，
                // 但要登记新别名，否则它后续发来的 focus / destroy 通知会落到模型外。
                twin.apply(snapshot)
                adopt(snapshot.element, for: twin)
                append(twin)
            } else if let twin = replacements[snapshot.element] {
                Log.write("无 wid 的 AX alias 合并 \(name) — \(snapshot.title.isEmpty ? "(无标题)" : snapshot.title)")
                twin.apply(snapshot)
                adopt(snapshot.element, for: twin)
                append(twin)
            } else {
                let window = AXWindow(snapshot: snapshot, runningApp: runningApp)
                adopt(snapshot.element, for: window)
                append(window)
            }
        }
        return alive
    }

    func window(for element: AXUIElement) -> AXWindow? { windows[element] }

    /// 为一次异步的“发现新 element”签发局部代次。**主线程调用。**
    func beginElementDiscovery(_ element: AXUIElement) -> UInt64 {
        nextElementGeneration &+= 1
        let next = nextElementGeneration
        elementGenerations[element] = next
        return next
    }

    func isCurrentElementDiscovery(_ element: AXUIElement, generation: UInt64) -> Bool {
        elementGenerations[element] == generation
    }

    @discardableResult
    func removeWindow(_ element: AXUIElement) -> AXWindow? {
        invalidateElementDiscovery(element)
        guard let window = windows.removeValue(forKey: element) else { return nil }
        aliasMissCounts.removeValue(forKey: element)
        unsubscribeWindow(element)
        let key = ObjectIdentifier(window)
        aliasesByWindow[key]?.remove(element)
        if let aliases = aliasesByWindow[key], !aliases.isEmpty {
            if window.axElement == element, let replacement = aliasesByWindow[key]?.first {
                window.adopt(replacement)
            }
            return nil
        }
        aliasesByWindow.removeValue(forKey: key)
        return window
    }

    /// 对账已确认整个物理窗口消失时调用。与 `removeWindow(_:)` 不同，它会撤掉该窗口的全部 AX 别名。
    @discardableResult
    func removePhysicalWindow(_ window: AXWindow) -> AXWindow? {
        let key = ObjectIdentifier(window)
        guard let aliases = aliasesByWindow.removeValue(forKey: key) else { return nil }
        for element in aliases {
            invalidateElementDiscovery(element)
            windows.removeValue(forKey: element)
            aliasMissCounts.removeValue(forKey: element)
            unsubscribeWindow(element)
        }
        return window
    }

    func allWindows() -> [AXWindow] {
        var unique: [AXWindow] = []
        var seen = Set<ObjectIdentifier>()
        for window in windows.values where seen.insert(ObjectIdentifier(window)).inserted { unique.append(window) }
        return unique
    }

    private func adopt(_ element: AXUIElement, for window: AXWindow) {
        windows[element] = window
        aliasesByWindow[ObjectIdentifier(window), default: []].insert(element)
        aliasMissCounts.removeValue(forKey: element)
        window.adopt(element)
        subscribeWindow(element)
    }

    /// 成功全量枚举后延迟清理过期 alias。
    ///
    /// 只清理“同一物理窗口至少有一个别名出现在本轮结果里”时缺席的 alias；完全不在当前
    /// Space 的窗口不会被碰。连续三轮仍未出现才撤订阅，避免 AX 枚举在重建期短暂漏一条。
    func pruneStaleAliases(afterSuccessfulEnumeration snapshots: [AXWindowSnapshot]) {
        let seenElements = Set(snapshots.map(\.element))
        let presentWindows = Set(seenElements.compactMap { windows[$0] }.map { ObjectIdentifier($0) })
        guard !presentWindows.isEmpty else { return }

        for element in Array(windows.keys) {
            guard let window = windows[element], presentWindows.contains(ObjectIdentifier(window)) else { continue }
            if seenElements.contains(element) {
                aliasMissCounts.removeValue(forKey: element)
                continue
            }
            let misses = (aliasMissCounts[element] ?? 0) + 1
            aliasMissCounts[element] = misses
            guard misses >= 3 else { continue }
            Log.write("清理陈旧 AX alias \(name) — \(window.displayTitle)")
            _ = removeWindow(element)
        }
    }

    /// 合并前先判定双向唯一的替换关系。同批新窗口、仍有别名出现在本轮的窗口，以及
    /// 同时匹配多个新元素的旧窗口，都不能靠标题和尺寸认作同一窗口。
    private func noIDReplacements(in snapshots: [AXWindowSnapshot]) -> [AXUIElement: AXWindow] {
        let present = Set(snapshots.compactMap { windows[$0.element] }.map(ObjectIdentifier.init))
        let previous = allWindows().filter { $0.cgWindowID == nil }
        guard previous.contains(where: { !present.contains(ObjectIdentifier($0)) }) else { return [:] }

        var candidates: [AXUIElement: AXWindow] = [:]
        var matchesByWindow: [ObjectIdentifier: Set<AXUIElement>] = [:]
        for snapshot in snapshots where snapshot.windowID == nil && windows[snapshot.element] == nil {
            let matches = previous.filter { $0.isConservativeAliasCandidate(for: snapshot) }
            for window in matches {
                matchesByWindow[ObjectIdentifier(window), default: []].insert(snapshot.element)
            }
            if matches.count == 1, !present.contains(ObjectIdentifier(matches[0])) {
                candidates[snapshot.element] = matches[0]
            }
        }
        return candidates.filter { matchesByWindow[ObjectIdentifier($0.value)]?.count == 1 }
    }

    private func invalidateElementDiscovery(_ element: AXUIElement) {
        // generation 全局单调，因此删掉记录也不会让未来同 hash 的新 element 与旧任务撞号。
        elementGenerations.removeValue(forKey: element)
    }

    // MARK: - AXObserver

    /// 对账与激活路径调用的健康检查。observer 被创建后也会重申期望订阅集合，
    /// 让一条短暂失败或重建期遗漏的通知重新进入现有退避机制。
    func ensureObserving() {
        guard observer != nil else {
            startObserving()
            return
        }
        for notification in Self.appNotifications { subscribe(axApp, notification) }
        for element in windows.keys { subscribeWindow(element) }
    }

    /// 新启动的 app 常常还没准备好接受 AX 调用（返回 .cannotComplete），需要退避重试。
    /// 创建 observer 也是 AX IPC，必须由 AXWorker 执行；主线程只在结果回来后改变模型状态。
    func startObserving(retriesLeft: Int = 5) {
        guard observer == nil, !observerCreationRetryPending else { return }
        observerCreationRetryPending = true
        let generation = observerGeneration
        let processID = self.pid
        AXWorker.shared.async {
            var created: AXObserver?
            let result = AXObserverCreate(processID, AppRecord.axCallback, &created)
            DispatchQueue.main.async { [weak self] in
                self?.completeObserverCreation(result, observer: created,
                                                generation: generation, retriesLeft: retriesLeft)
            }
        }
    }

    func stopObserving() {
        observerGeneration &+= 1
        observerCreationRetryPending = false
        pendingSubscriptionRetries.removeAll()
        subscriptionRequestsInFlight.removeAll()
        subscriptionRetryAttempts.removeAll()
        unsupportedSubscriptions.removeAll()
        guard let observer else {
            registeredSubscriptions.removeAll()
            return
        }
        for subscription in registeredSubscriptions {
            remove(subscription, from: observer)
        }
        registeredSubscriptions.removeAll()
        AXWorker.shared.detach(observer)
        self.observer = nil
    }

    deinit { stopObserving() }

    private func subscribeWindow(_ element: AXUIElement) {
        guard observer != nil else { return }
        for notification in Self.windowNotifications { subscribe(element, notification) }
    }

    private func unsubscribeWindow(_ element: AXUIElement) {
        let subscriptions = Set(registeredSubscriptions.filter { $0.element == element })
        if let observer {
            for subscription in subscriptions {
                remove(subscription, from: observer)
            }
        }
        registeredSubscriptions.subtract(subscriptions)
        unsupportedSubscriptions = Set(unsupportedSubscriptions.filter { $0.element != element })
        subscriptionRetryAttempts = Dictionary(uniqueKeysWithValues:
            subscriptionRetryAttempts.filter { $0.key.element != element })
        pendingSubscriptionRetries = Set(pendingSubscriptionRetries.filter { $0.element != element })
        subscriptionRequestsInFlight = Set(subscriptionRequestsInFlight.filter { $0.element != element })
    }

    private func subscribe(_ element: AXUIElement, _ notification: String) {
        guard let observer else { return }
        let subscription = Subscription(element: element, notification: notification)
        guard !registeredSubscriptions.contains(subscription),
              !unsupportedSubscriptions.contains(subscription),
              !pendingSubscriptionRetries.contains(subscription),
              !subscriptionRequestsInFlight.contains(subscription) else { return }
        subscriptionRequestsInFlight.insert(subscription)
        let generation = observerGeneration
        // refcon 里只塞 pid 整数，绝不塞对象指针 —— 避免 AppRecord 释放后回调悬垂
        let refcon = UnsafeMutableRawPointer(bitPattern: Int(pid))
        AXWorker.shared.async {
            let result = AXObserverAddNotification(observer, element, notification as CFString, refcon)
            DispatchQueue.main.async { [weak self] in
                self?.completeSubscription(subscription, on: observer, result: result, generation: generation)
            }
        }
    }

    private func completeObserverCreation(_ result: AXError, observer created: AXObserver?,
                                          generation: UInt64, retriesLeft: Int) {
        guard observerGeneration == generation, observer == nil else { return }
        observerCreationRetryPending = false
        guard result == .success, let created else {
            Log.write("AXObserverCreate 失败 \(name) pid=\(pid): \(result)")
            scheduleObserverCreationRetry(generation: generation, retriesLeft: retriesLeft)
            return
        }
        observer = created
        AXWorker.shared.attach(created)   // run loop source 挂到 AX 专用线程
        for notification in Self.appNotifications { subscribe(axApp, notification) }
        for element in windows.keys { subscribeWindow(element) }
    }

    private func scheduleObserverCreationRetry(generation: UInt64, retriesLeft: Int) {
        guard retriesLeft > 0, observerGeneration == generation, observer == nil else { return }
        observerCreationRetryPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.observerGeneration == generation, self.observer == nil else { return }
            self.observerCreationRetryPending = false
            self.startObserving(retriesLeft: retriesLeft - 1)
        }
    }

    private func completeSubscription(_ subscription: Subscription, on observer: AXObserver,
                                      result: AXError, generation: UInt64) {
        guard observerGeneration == generation else {
            if result == .success || result == .notificationAlreadyRegistered {
                remove(subscription, from: observer)
            }
            return
        }
        subscriptionRequestsInFlight.remove(subscription)
        guard self.observer != nil, isTracked(subscription.element) else {
            if result == .success || result == .notificationAlreadyRegistered {
                remove(subscription, from: observer)
            }
            return
        }
        switch result {
        case .success, .notificationAlreadyRegistered:
            registeredSubscriptions.insert(subscription)
            subscriptionRetryAttempts.removeValue(forKey: subscription)
            pendingSubscriptionRetries.remove(subscription)
        case .notificationUnsupported, .notImplemented:
            unsupportedSubscriptions.insert(subscription)
            subscriptionRetryAttempts.removeValue(forKey: subscription)
            pendingSubscriptionRetries.remove(subscription)
            Log.write("AX 通知不支持 \(name) / \(subscription.notification): \(result)")
        default:
            Log.write("AX 通知订阅失败 \(name) / \(subscription.notification): \(result)，稍后重试")
            scheduleSubscriptionRetry(subscription)
        }
    }

    /// 移除也可能同步 IPC；保持和 add 在同一条 AXWorker run loop 上的顺序。
    private func remove(_ subscription: Subscription, from observer: AXObserver) {
        AXWorker.shared.async {
            AXObserverRemoveNotification(observer, subscription.element, subscription.notification as CFString)
        }
    }

    private func scheduleSubscriptionRetry(_ subscription: Subscription) {
        guard observer != nil, !pendingSubscriptionRetries.contains(subscription) else { return }
        let attempt = subscriptionRetryAttempts[subscription, default: 0]
        subscriptionRetryAttempts[subscription] = attempt + 1
        pendingSubscriptionRetries.insert(subscription)
        let delay = min(30, 0.5 * pow(2, Double(min(attempt, 6))))
        let generation = observerGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                  self.observerGeneration == generation,
                  self.observer != nil,
                  self.pendingSubscriptionRetries.remove(subscription) != nil,
                  self.isTracked(subscription.element) else { return }
            self.subscribe(subscription.element, subscription.notification)
        }
    }

    private func isTracked(_ element: AXUIElement) -> Bool {
        element == axApp || windows[element] != nil
    }

    /// C 函数指针，不能捕获上下文。回调在 AXWorker 线程触发，统一 hop 到主线程再改状态。
    private static let axCallback: AXObserverCallback = { _, element, notification, refcon in
        let pid = pid_t(Int(bitPattern: refcon))
        let name = notification as String
        DispatchQueue.main.async {
            WindowStore.shared.handleAXNotification(name, element: element, pid: pid)
        }
    }
}
