import AppKit
import ServiceManagement

/// 开机自启的封装。
///
/// 用 `SMAppService.mainApp` 而不是 `/Library/LaunchAgents`：注册与撤销都在应用内完成，
/// 用户可自主开关，且天然按用户隔离 —— 本机每个账户各自决定要不要自启，互不影响。
///
/// 实测结论（macOS 15.7.7）：BTM（后台任务管理）**接受自签名未公证的 app**，
/// `register()` 后状态直接变 `enabled` 而非 `requiresApproval`，
/// 在「系统设置 → 通用 → 登录项与扩展」中正常显示（仅缺开发者署名）。
enum LaunchAtLogin {

    /// 是否安装在 /Applications。
    ///
    /// 这是能否开启自启的前置条件：`SMAppService` 注册的是**具体路径**，
    /// 若在构建暂存区开启，注册的会是随时会被下一次构建覆盖的开发版本。
    static var isInStandardLocation: Bool {
        Bundle.main.bundlePath.hasPrefix("/Applications/")
    }

    static var currentLocation: String { Bundle.main.bundlePath }

    // MARK: - 状态

    enum State {
        case enabled              // 已启用，登录时会自动启动
        case disabled             // 未启用
        case requiresApproval     // 已注册，但还需用户在系统设置里批准
        case unavailable(String)  // 不可用（未安装到 /Applications 等），附原因

        var isOn: Bool { if case .enabled = self { return true }; return false }
    }

    static var state: State {
        guard isInStandardLocation else {
            return .unavailable("需先安装到 /Applications 才能开启")
        }
        switch SMAppService.mainApp.status {
        case .enabled:          return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered:    return .disabled
        case .notFound:         return .disabled
        @unknown default:       return .disabled
        }
    }

    // MARK: - 开关

    /// 返回是否操作成功。失败原因已写入日志。
    @discardableResult
    static func set(_ enabled: Bool) -> Bool {
        guard isInStandardLocation else {
            Log.write("拒绝开启自启：当前运行位置不是 /Applications（\(currentLocation)）")
            return false
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
                Log.write("已开启开机自启")
            } else {
                try SMAppService.mainApp.unregister()
                Log.write("已关闭开机自启")
            }
            return true
        } catch {
            let ns = error as NSError
            Log.write("开机自启切换失败：\(ns.localizedDescription)（\(ns.domain) code=\(ns.code)）")
            return false
        }
    }

    /// 供启动日志与诊断使用的可读描述
    static var description: String {
        switch state {
        case .enabled:                return "已开启"
        case .disabled:               return "未开启"
        case .requiresApproval:       return "待系统批准"
        case .unavailable(let reason): return "不可用（\(reason)）"
        }
    }

    /// 打开系统设置的「登录项」面板，用于待批准状态下引导用户
    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
