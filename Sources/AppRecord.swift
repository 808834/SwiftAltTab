import AppKit
import ApplicationServices

/// 单个 app 的 AX 上下文：app 元素 + 一个共享的 AXObserver + 该 app 的窗口集合。
///
/// 线程约定：`windows` 只在主线程读写；`enumerateBlocking()` 只在 AXWorker 队列上调用。
final class AppRecord {
    let pid: pid_t
    let runningApp: NSRunningApplication
    let axApp: AXUIElement

    private var observer: AXObserver?
    /// 已订阅窗口级通知的元素，避免重复订阅
    private var observedWindows = Set<AXUIElement>()

    /// 该 app 的窗口，按 AXUIElement 索引
    private(set) var windows: [AXUIElement: AXWindow] = [:]

    var name: String { runningApp.localizedName ?? "?" }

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
    /// 就用远程 token 暴力枚举把它们的 AX 元素找出来（见 `SpaceProbe.liveWindowIDs`）。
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
    var knownWindowIDs: Set<CGWindowID> { Set(windows.values.compactMap(\.cgWindowID)) }

    /// 读取当前聚焦的窗口元素。**只在 AXWorker 队列上调用。**
    ///
    /// 实测不少应用读不到这个属性（iTerm2 / Telegram / DataGrip / Lightroom /
    /// Activity Monitor 都是），所以调用方必须准备好回退，不能假定它一定有值。
    func focusedWindowBlocking() -> AXUIElement? {
        axApp.elementAttribute(kAXFocusedWindowAttribute)
            ?? axApp.elementAttribute(kAXMainWindowAttribute)
    }

    // MARK: - 窗口集合（主线程）

    /// 用一轮枚举结果对账：新增缺失窗口、更新已有窗口，返回本轮实际存在的窗口。
    @discardableResult
    func merge(_ snapshots: [AXWindowSnapshot]) -> [AXWindow] {
        var alive: [AXWindow] = []
        for snapshot in snapshots {
            if let existing = windows[snapshot.element] {
                existing.apply(snapshot)
                alive.append(existing)
            } else if let wid = snapshot.windowID,
                      let twin = windows.values.first(where: { $0.cgWindowID == wid }) {
                // 同一个 CGWindowID 出现在另一个**不相等**的 AX 元素下（实测 WeChat：
                // 暴力枚举拿到的元素与 kAXWindows 列出的不相等）。视作同一个窗口，不建第二条。
                twin.apply(snapshot)
                alive.append(twin)
            } else {
                let window = AXWindow(snapshot: snapshot, runningApp: runningApp)
                windows[snapshot.element] = window
                subscribeWindow(snapshot.element)
                alive.append(window)
            }
        }
        return alive
    }

    func window(for element: AXUIElement) -> AXWindow? { windows[element] }

    @discardableResult
    func removeWindow(_ element: AXUIElement) -> AXWindow? {
        unsubscribeWindow(element)
        return windows.removeValue(forKey: element)
    }

    func allWindows() -> [AXWindow] { Array(windows.values) }

    // MARK: - AXObserver

    var isObserving: Bool { observer != nil }

    /// 新启动的 app 常常还没准备好接受 AX 调用（返回 .cannotComplete），需要退避重试。
    func startObserving(retriesLeft: Int = 5) {
        guard observer == nil else { return }
        var created: AXObserver?
        let err = AXObserverCreate(pid, AppRecord.axCallback, &created)
        guard err == .success, let created else {
            if retriesLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.startObserving(retriesLeft: retriesLeft - 1)
                }
            }
            return
        }
        observer = created
        AXWorker.shared.attach(created)   // run loop source 挂到 AX 专用线程
        for notification in Self.appNotifications { subscribe(axApp, notification) }
        for element in windows.keys { subscribeWindow(element) }
    }

    func stopObserving() {
        guard let observer else { return }
        for notification in Self.appNotifications {
            AXObserverRemoveNotification(observer, axApp, notification as CFString)
        }
        for element in observedWindows {
            for notification in Self.windowNotifications {
                AXObserverRemoveNotification(observer, element, notification as CFString)
            }
        }
        observedWindows.removeAll()
        AXWorker.shared.detach(observer)
        self.observer = nil
    }

    deinit { stopObserving() }

    private func subscribeWindow(_ element: AXUIElement) {
        guard observer != nil, !observedWindows.contains(element) else { return }
        observedWindows.insert(element)
        for notification in Self.windowNotifications { subscribe(element, notification) }
    }

    private func unsubscribeWindow(_ element: AXUIElement) {
        guard let observer, observedWindows.remove(element) != nil else { return }
        for notification in Self.windowNotifications {
            AXObserverRemoveNotification(observer, element, notification as CFString)
        }
    }

    private func subscribe(_ element: AXUIElement, _ notification: String) {
        guard let observer else { return }
        // refcon 里只塞 pid 整数，绝不塞对象指针 —— 避免 AppRecord 释放后回调悬垂
        let refcon = UnsafeMutableRawPointer(bitPattern: Int(pid))
        AXObserverAddNotification(observer, element, notification as CFString, refcon)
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
