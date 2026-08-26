import AppKit
import CoreGraphics

/// 面板可见期间轮询硬件修饰键状态，兜底「松开 Option」。
///
/// 为什么必须有它：即使 event tap 正常，仍有场景收不到 flagsChanged ——
/// 切 Space、锁屏、屏保、Mission Control 抢焦点、被更靠前的 tap 吞掉事件。
/// 而在 Carbon 降级模式下根本就没有 flagsChanged 来源。
///
/// 关键：`CGEventSource.flagsState` 读的是硬件修饰键实时状态，
/// **不需要任何 TCC 权限**，所以它在无权限时也能工作。
final class ModifierWatchdog {
    private var timer: Timer?
    private var hold: CGEventFlags = []
    private var missCount = 0

    var onReleased: (() -> Void)?

    /// 连续 `requiredMisses` 次读到不含持有键才确认，防抖
    private let requiredMisses = 2
    private let interval: TimeInterval = 0.04

    func start(hold: CGEventFlags) {
        stop()
        guard !hold.isEmpty else { return }
        self.hold = hold
        missCount = 0

        // 极短按的情况：面板还没画出来键就松了，立即确认
        guard !currentFlags().intersection(hold).isEmpty else {
            DispatchQueue.main.async { [weak self] in self?.onReleased?() }
            return
        }

        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.currentFlags().intersection(self.hold).isEmpty {
                self.missCount += 1
                guard self.missCount >= self.requiredMisses else { return }
                self.stop()
                self.onReleased?()
            } else {
                self.missCount = 0
            }
        }
        // .common：面板淡入动画期间 timer 不能停
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        missCount = 0
    }

    private func currentFlags() -> CGEventFlags {
        CGEventSource.flagsState(.combinedSessionState)
            .intersection(HotkeyBinding.significant)
    }
}
