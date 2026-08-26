import AppKit

/// MRU 顺序的跨启动持久化。
///
/// 为什么需要它：MRU 靠 AXObserver 在运行期间增量累积，一旦退出就全丢了。
/// 重新启动后只能用「当前屏幕上的窗口层级」去猜，而层级顺序**只覆盖当前空间的可见窗口**——
/// 最小化的、在其他空间的窗口全部并列排在末尾且顺序随机，
/// 于是「最近激活的排前面」在每次重启后都不成立。
///
/// 窗口没有跨重启稳定的系统级标识（CGWindowID 每次重启都会变，AXUIElement 更是进程内的），
/// 所以用 `bundleID ⧉ 窗口标题` 作为近似身份。标题会变、也可能重名，
/// 但对「恢复大致的最近使用顺序」这个用途足够，且失配只会退化成排到末尾，不会出错。
enum MRUStore {

    private static let defaultsKey = "mruOrder"
    /// 只保留最近这么多条，避免长期使用后无限膨胀
    private static let capacity = 300

    static func key(bundleID: String?, appName: String, title: String) -> String {
        "\(bundleID ?? appName)⧉\(title)"
    }

    static func key(for window: AXWindow) -> String {
        key(bundleID: window.runningApp.bundleIdentifier,
            appName: window.appName,
            title: window.title)
    }

    // MARK: - 读写

    /// 返回 key → 名次（0 表示最近使用）
    static func loadRanks() -> [String: Int] {
        guard let saved = UserDefaults.standard.array(forKey: defaultsKey) as? [String] else { return [:] }
        var ranks: [String: Int] = [:]
        for (index, key) in saved.enumerated() where ranks[key] == nil {
            ranks[key] = index
        }
        return ranks
    }

    static func save(_ windows: [AXWindow]) {
        var keys: [String] = []
        var seen = Set<String>()
        for window in windows {
            let key = key(for: window)
            guard seen.insert(key).inserted else { continue }   // 同名窗口只留最靠前的那个
            keys.append(key)
            if keys.count >= capacity { break }
        }
        UserDefaults.standard.set(keys, forKey: defaultsKey)
    }

    // MARK: - 排序名次

    /// 冷启动时给窗口算一个排序名次，三段式：
    /// 1. 上次退出前记录过的窗口 —— 沿用上次的 MRU 名次
    /// 2. 没记录过、但当前在屏幕上 —— 按窗口层级（z-order）排，越靠前越可能是刚用过的
    /// 3. 没记录过、也不在屏幕上（最小化 / 其他空间）—— 排到最后
    ///
    /// 三段之间用固定的偏移量隔开，保证段内比较不会跨段串位。
    static func bootstrapRank(for window: AXWindow,
                              ranks: [String: Int],
                              zOrder: [CGWindowID: Int],
                              fallbackIndex: Int) -> Int {
        if let rank = ranks[key(for: window)] { return rank }
        if let wid = window.cgWindowID, let z = zOrder[wid] { return 1_000_000 + z }
        return 2_000_000 + fallbackIndex
    }
}
