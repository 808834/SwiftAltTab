import Foundation

/// 写文件的日志。
///
/// 为什么不用 NSLog：应用通过 LaunchServices（`open`）启动时 stderr 是丢弃的，
/// 而 NSLog 的内容在本机 unified log 里也查不到（实测 `log show` 检索不到）。
/// 排查间歇性问题需要能事后翻查的证据，所以直接落文件。
enum Log {
    /// 本应用全部运行产物的落点。**按用户隔离**——
    /// 早期写在 /tmp 下的固定路径，多个用户同时登录时文件归先写者所有，
    /// 另一方写入失败或读到对方的内容。
    static let directory = NSHomeDirectory() + "/Library/Logs/SwiftAltTab"
    static let path = directory + "/SwiftAltTab.log"

    /// 确保产物目录存在。诊断命令写文件前也要调用。
    @discardableResult
    static func ensureDirectory() -> Bool {
        (try? FileManager.default.createDirectory(atPath: directory,
                                                  withIntermediateDirectories: true)) != nil
    }

    /// 超过这个大小就轮转，避免长期运行把磁盘写满
    private static let maxBytes = 512 * 1024
    private static let queue = DispatchQueue(label: "com.swiftalttab.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date()))  \(message)\n"
        NSLog("SwiftAltTab: %@", message)     // 从终端直接运行时仍然可见
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            ensureDirectory()   // 目录可能尚不存在（首次运行 / 被用户删掉）
            rotateIfNeeded()
            guard let handle = FileHandle(forWritingAtPath: path) else {
                try? data.write(to: URL(fileURLWithPath: path))
                return
            }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    private static func rotateIfNeeded() {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        guard let size = attrs?[.size] as? Int, size > maxBytes else { return }
        try? FileManager.default.removeItem(atPath: path + ".1")
        try? FileManager.default.moveItem(atPath: path, toPath: path + ".1")
    }
}
