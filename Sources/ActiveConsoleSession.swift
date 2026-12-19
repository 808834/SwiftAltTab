import CoreGraphics
import Foundation

/// 当前物理控制台所属的登录用户。
///
/// macOS 快速用户切换时，多个用户的 SwiftAltTab 进程可能同时存在，
/// 但会话级键盘事件仍可能被多个进程看到。只有当前活跃用户的实例
/// 才应该消费 Option+Tab；切换用户后由另一个实例接管。
enum ActiveConsoleSession {
    static func belongsToCurrentUser(requireConsole: Bool = false) -> Bool {
        guard let raw = CGSessionCopyCurrentDictionary() as? [String: Any],
              let activeUser = raw[kCGSessionUserNameKey as String] as? String
        else {
            // 读取不到会话信息时保守放行，避免在异常环境下彻底失去热键。
            return !requireConsole
        }
        return activeUser == NSUserName() && (!requireConsole || raw[kCGSessionOnConsoleKey as String] as? Bool == true)
    }
}
