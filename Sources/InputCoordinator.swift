import AppKit

/// 输入层总协调：优先 CGEventTap；无辅助功能权限时降级 Carbon；权限恢复后自动热升级。
final class InputCoordinator {
    enum Mode: CustomStringConvertible {
        case eventTap, carbonFallback, unavailable

        var description: String {
            switch self {
            case .eventTap:       return "CGEventTap"
            case .carbonFallback: return "Carbon 降级"
            case .unavailable:    return "不可用"
            }
        }
    }

    private(set) var mode: Mode = .unavailable
    private var engine: HotkeyEngine?
    private var upgradeTimer: Timer?

    var onEvent: ((HotkeyEvent) -> Void)?
    var onUserKeyActivity: (() -> Void)?
    var isPanelVisible: () -> Bool = { false }
    /// 模式变化时通知外部（面板要据此决定是否 makeKey）
    var onModeChange: ((Mode) -> Void)?

    /// 降级模式下面板必须成为 key window 才能收到导航键
    var panelNeedsKeyWindow: Bool { engine?.requiresKeyWindow ?? true }

    func start() { rebuild() }

    func rebuild() {
        engine?.stop()
        engine = nil

        if Permissions.accessibilityGranted {
            let tap = EventTapHotkeyEngine()
            wire(tap)
            tap.onFailure = { [weak self] in self?.rebuild() }
            if tap.start() {
                engine = tap
                mode = .eventTap
                stopUpgradePolling()
                Log.write("输入层 = CGEventTap")
                onModeChange?(mode)
                return
            }
        }

        let carbon = CarbonHotkeyEngine()
        wire(carbon)
        if carbon.start() {
            engine = carbon
            mode = .carbonFallback
            Log.write("输入层 = Carbon 降级（缺少辅助功能权限）")
        } else {
            mode = .unavailable
            Log.write("输入层不可用（热键可能被其他程序占用）")
        }
        startUpgradePolling()
        onModeChange?(mode)
    }

    private func wire(_ engine: HotkeyEngine) {
        engine.bindings = HotkeyBinding.defaults
        engine.isPanelVisible = { [weak self] in self?.isPanelVisible() ?? false }
        engine.onEvent = { [weak self] event in self?.onEvent?(event) }
        engine.onUserKeyActivity = { [weak self] in self?.onUserKeyActivity?() }
    }

    /// 降级模式下每 2 秒探一次权限，用户在系统设置里一勾就自动升级到 tap，无需重启
    private func startUpgradePolling() {
        guard upgradeTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.mode != .eventTap, Permissions.accessibilityGranted else { return }
            Log.write("检测到辅助功能已授权，升级到 CGEventTap")
            self.rebuild()
        }
        RunLoop.main.add(timer, forMode: .common)
        upgradeTimer = timer
    }

    private func stopUpgradePolling() {
        upgradeTimer?.invalidate()
        upgradeTimer = nil
    }
}
