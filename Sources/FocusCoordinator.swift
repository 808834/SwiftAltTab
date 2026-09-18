import AppKit
import ApplicationServices
import Foundation

/// 串行化「把哪个窗口放到屏幕最前面」这一意图。
///
/// AX raise 是同步 IPC，但执行者会异步返回：用户能在一次卡住的 raise 完成前，再选中另一个窗口。
/// 这里用 generation 表达「最后一次选择获胜」。过期操作每完成一个不可撤销的屏幕操作后，至多安排一次
/// 对最新意图的修复；调用方不需要知道并发细节。
final class FocusCoordinator {
    /// 在主线程创建的不可变激活目标。后台 AX 操作只能读取它，绝不能再读取会被 alias 合并更新的
    /// `AXWindow.axElement`；否则一次正常的 AX 重建也会把一个 intent 的目标悄悄换掉。
    struct Target {
        let element: AXUIElement
        let pid: pid_t
        let runningApp: NSRunningApplication
        let appName: String
        let displayTitle: String
    }

    struct Intent {
        let generation: UInt64
        let target: Target
        /// 仅供主线程在 intent 成功后更新 MRU；后台 AX 闭包绝不能读取它。
        let sourceWindow: AXWindow
    }

    private let lock = NSLock()
    private var nextGeneration: UInt64 = 0
    private var latest: Intent?
    private var repairedGeneration: UInt64 = 0
    /// 当前 intent 发出的 app.activate / AXRaise 尚可能送来旧的 Workspace / AX 通知。
    /// 到期后必须自动放行，避免一个卡死 app 永久屏蔽用户在外部的真实切换。
    private var pendingObservationGeneration: UInt64?
    private var pendingObservationDeadline: Date?
    private let observationGrace: TimeInterval = 2

    /// 记录一次新的用户选择，并让所有较早的操作失效。
    func begin(target: AXWindow) -> Intent {
        lock.lock(); defer { lock.unlock() }
        nextGeneration &+= 1
        let frozen = Target(element: target.axElement,
                            pid: target.pid,
                            runningApp: target.runningApp,
                            appName: target.appName,
                            displayTitle: target.displayTitle)
        let intent = Intent(generation: nextGeneration, target: frozen, sourceWindow: target)
        latest = intent
        return intent
    }

    /// 操作可在 AX 后台队列调用，所以不能依赖主线程隔离。
    func isCurrent(_ intent: Intent) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return latest?.generation == intent.generation
    }

    /// 一个 intent 准备再次触及屏幕时调用（首次执行或修复执行）。在它 settle 前，来自其他 app 的
    /// 激活/聚焦回调被视为旧 intent 的回声，不得重排 MRU。
    func prepareAttempt(_ intent: Intent) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard latest?.generation == intent.generation else { return false }
        pendingObservationGeneration = intent.generation
        pendingObservationDeadline = Date().addingTimeInterval(observationGrace)
        return true
    }

    /// 最新 intent 已完成其最终 AX 操作。事件门仍保留到 deadline：WindowServer / AX 通知的
    /// 投递顺序不保证落在操作完成之前，立即放开会让旧 app 的最后一条通知重新抢走 MRU。
    func settle(_ intent: Intent) {
        lock.lock(); defer { lock.unlock() }
        guard pendingObservationGeneration == intent.generation else { return }
        // deadline 到 `permitsObservedFocus` 时惰性清理。
    }

    /// Workspace / AX 通知能否作为“用户目前在用这个 app”的证据来重排 MRU。
    /// 只在最新 intent 正在执行的很短窗口内拒绝其他 pid；超时后保守地把一切当真实外部动作。
    func permitsObservedFocus(pid: pid_t) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let latest,
              pendingObservationGeneration == latest.generation,
              let deadline = pendingObservationDeadline else { return true }
        guard Date() < deadline else {
            pendingObservationGeneration = nil
            pendingObservationDeadline = nil
            return true
        }
        return latest.target.pid == pid
    }

    /// 已过期的操作若刚改变过前台 / z-order，需要把最新选择重申一次。
    /// 同一最新意图只修复一次，避免多个慢 AX 调用形成重试风暴。
    func repairAfterStaleScreenMutation(_ intent: Intent) -> Intent? {
        lock.lock(); defer { lock.unlock() }
        guard let latest, latest.generation != intent.generation else { return nil }
        guard repairedGeneration != latest.generation else { return nil }
        repairedGeneration = latest.generation
        return latest
    }
}
