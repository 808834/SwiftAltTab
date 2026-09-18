import AppKit

/// 切换器一次展示周期的模型接口。
///
/// UI 只需要知道是否可展示、要显示哪些卡片，以及用户最终选中了哪张；MRU 冻结、关闭后的
/// 对账和 focus 时序都藏在这里，避免 `SwitcherController` 变成 WindowStore 的第二个编排者。
final class SwitcherSession {
    /// 面板的一张不可变卡片。它刻意不暴露 AXWindow：展示期间的 AX 对账可以继续更新运行时
    /// 模型，但不能把一张已画出的卡片悄悄改成另一个窗口的标题、缩略图 ID 或状态。
    struct Card {
        let appName: String
        let appIcon: NSImage?
        let displayTitle: String
        let frame: CGRect
        let windowID: CGWindowID?
        let displayState: WindowDisplayState

        init(window: AXWindow) {
            appName = window.appName
            appIcon = window.appIcon
            displayTitle = window.displayTitle
            frame = window.frame
            windowID = window.cgWindowID
            displayState = window.displayState
        }
    }

    enum StartResult {
        case unavailable
        case insufficientWindows
        case ready([Card])
    }

    static let shared = SwitcherSession(store: .shared)

    private let store: WindowStore
    private var active = false
    /// 与 Card 同下标的运行时目标。这个细节不交给展示层，避免它在面板可见期间握住可变窗口模型。
    private var activeTargets: [AXWindow] = []

    init(store: WindowStore) {
        self.store = store
    }

    func begin() -> StartResult {
        guard store.isReady else { return .unavailable }
        let windows = store.snapshotForSwitcher()
        guard windows.count > 1 else { return .insufficientWindows }
        store.beginSwitcherPresentation()
        active = true
        activeTargets = windows
        return .ready(windows.map(Card.init(window:)))
    }

    /// 关闭展示周期；控制器只回传面板快照里的下标。取消传 nil，绝不触碰呼出前的前台应用。
    func finish(selecting index: Int?) {
        guard active else { return }
        active = false
        let target = index.flatMap { activeTargets.indices.contains($0) ? activeTargets[$0] : nil }
        activeTargets = []
        store.endSwitcherPresentation()
        if let target { store.activate(target) }
    }
}
