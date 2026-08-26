import AppKit
import ApplicationServices

/// 权限管理。
///
/// - **辅助功能**：硬性必需。整个窗口模型建立在 AX API 之上；没有它既枚举不到真实窗口，
///   也无法精确切换到指定窗口，全局热键也只能降级。
/// - **屏幕录制**：可选。仅影响缩略图预览，未授权时用应用图标占位。
enum Permissions {

    // MARK: - 辅助功能

    static var accessibilityGranted: Bool { AXIsProcessTrusted() }

    /// 请求辅助功能授权（弹出系统对话框）。
    /// 注意：同一个 app 身份系统只会弹一次；被拒绝后只能手动去系统设置里开启。
    @discardableResult
    static func requestAccessibility() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        openSettings("Privacy_Accessibility")
    }

    // MARK: - 屏幕录制

    static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    static func requestScreenRecording() -> Bool { CGRequestScreenCaptureAccess() }

    static func openScreenRecordingSettings() {
        openSettings("Privacy_ScreenCapture")
    }

    // MARK: - 授权轮询

    private static var watcher: Timer?

    /// 轮询等待辅助功能授权。授权对**已运行的进程即时生效**，不需要重启 App。
    /// 已授权时立即回调。
    static func waitForAccessibility(_ granted: @escaping () -> Void) {
        if accessibilityGranted { granted(); return }
        watcher?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { t in
            guard accessibilityGranted else { return }
            t.invalidate()
            watcher = nil
            granted()
        }
        // .common 模式：菜单弹出 / 窗口拖拽期间也要继续轮询
        RunLoop.main.add(timer, forMode: .common)
        watcher = timer
    }

    // MARK: -

    private static func openSettings(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
        else { return }
        NSWorkspace.shared.open(url)
    }
}
