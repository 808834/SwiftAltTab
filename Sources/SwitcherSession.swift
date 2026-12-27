import AppKit

/// 切换器一次展示周期的模型接口。
///
/// UI 只需要知道是否可展示、要显示哪些卡片，以及用户最终选中了哪张；MRU 冻结、关闭后的
/// 对账和 focus 时序都藏在这里，避免 `SwitcherController` 变成 WindowStore 的第二个编排者。
final class SwitcherSession {
    /// 面板的一张不可变卡片。它刻意不暴露 AXWindow：展示期间的 AX 对账可以继续更新运行时
    /// 模型，但不能把一张已画出的卡片悄悄改成另一个窗口的标题、缩略图 ID 或状态。
    struct Card {
        enum ThumbnailSource: Equatable {
            case window(CGWindowID?)
            case activeBrowserTab(windowID: CGWindowID?, tabCacheKey: String)
            case backgroundBrowserTab(tabCacheKey: String)
        }

        let appName: String
        let appIcon: NSImage?
        let displayTitle: String
        let frame: CGRect
        let windowID: CGWindowID?
        let displayState: WindowDisplayState
        let thumbnailSource: ThumbnailSource
        let badgeOverride: (symbol: String, tooltip: String)?

        init(window: AXWindow) {
            appName = window.appName
            appIcon = window.appIcon
            displayTitle = window.displayTitle
            frame = window.frame
            windowID = window.cgWindowID
            displayState = window.displayState
            thumbnailSource = .window(window.cgWindowID)
            badgeOverride = nil
        }

        init(edgeTab entry: EdgeTabStore.ResolvedTabEntry) {
            let window = entry.window
            let target = entry.target
            appName = window.appName
            appIcon = window.appIcon
            displayTitle = target.title.isEmpty ? window.displayTitle : target.title
            frame = window.frame
            windowID = window.cgWindowID
            displayState = window.displayState
            if target.isActiveInWindow {
                thumbnailSource = .activeBrowserTab(windowID: window.cgWindowID, tabCacheKey: target.cacheKey)
                badgeOverride = nil
            } else {
                thumbnailSource = .backgroundBrowserTab(tabCacheKey: target.cacheKey)
                // 若宿主窗口处于最小化/隐藏/跨空间，优先显示窗口级状态角标；普通可见窗口下的后台标签显示网页标签角标
                badgeOverride = (window.displayState == .visible)
                    ? ("globe", "Edge 后台标签页 — 确认后直接切换到此标签")
                    : nil
            }
        }
    }

    enum StartResult {
        case unavailable
        case insufficientWindows
        case ready([Card])
    }

    private enum ActiveTarget {
        case window(AXWindow)
        case edgeTab(EdgeTabStore.ResolvedTabEntry)
    }

    static let shared = SwitcherSession(store: .shared)

    private let store: WindowStore
    private var active = false
    /// 与 Card 同下标的运行时目标。这个细节不交给展示层，避免它在面板可见期间握住可变窗口模型。
    private var activeTargets: [ActiveTarget] = []

    init(store: WindowStore) {
        self.store = store
    }

    func begin() -> StartResult {
        guard store.isReady else { return .unavailable }
        let windows = store.snapshotForSwitcher()
        let items = EdgeTabStore.shared.expandForSwitcher(windows: windows)
        EdgeTabStore.shared.scheduleSync(delay: .milliseconds(15))
        guard items.count > 1 else { return .insufficientWindows }
        store.beginSwitcherPresentation()
        active = true
        activeTargets = items.map { item in
            switch item {
            case .window(let win):
                return .window(win)
            case .edgeTab(let tab):
                return .edgeTab(tab)
            }
        }
        let cards = items.map { item in
            switch item {
            case .window(let win):
                return Card(window: win)
            case .edgeTab(let tab):
                return Card(edgeTab: tab)
            }
        }
        return .ready(cards)
    }

    /// 关闭展示周期；控制器只回传面板快照里的下标。取消传 nil，绝不触碰呼出前的前台应用。
    func finish(selecting index: Int?) {
        guard active else { return }
        active = false
        let target = index.flatMap { activeTargets.indices.contains($0) ? activeTargets[$0] : nil }
        activeTargets = []
        store.endSwitcherPresentation()
        guard let target else { return }
        switch target {
        case .window(let window):
            store.activate(window)
        case .edgeTab(let resolved):
            EdgeTabStore.shared.activateTab(resolved.target, in: resolved.window)
            store.activate(resolved.window)
        }
    }
}
