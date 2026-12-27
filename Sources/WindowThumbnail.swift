import AppKit
import CoreGraphics

/// 缩略图异步生成 + 内存缓存。
///
/// 缓存**不随面板关闭清空**（旧实现每次 `hidePanel` 都 `clear()`，导致每次呼出都要
/// 重新截图全部窗口，面板先显示一片灰）。改为按窗口失效 + TTL 过期 + LRU 上限。
final class ThumbnailStore {
    static let shared = ThumbnailStore()

    private struct Entry {
        let image: NSImage
        let capturedAt: Date
    }

    /// 所有对 cache / order / tabCache / tabOrder 的访问都必须持有 lock —— 读发生在调用线程，写发生在后台队列
    private var cache: [CGWindowID: Entry] = [:]
    private var order: [CGWindowID] = []          // 尾部最新
    private var tabCache: [String: Entry] = [:]
    private var tabOrder: [String] = []           // 尾部最新
    private let lock = NSLock()
    private let capacity = 160
    private let tabCapacity = 24
    /// 超过这个时间的缓存图仍会**立即返回**（避免灰屏），同时在后台重抓一张淡入替换。
    /// 取 5 秒是折中：可见窗口的内容会变，太长会看到过期画面；
    /// 太短则每次呼出面板都要重抓全部窗口。
    private let refreshTTL: TimeInterval = 5

    private let queue = DispatchQueue(label: "com.swiftalttab.thumbnail", qos: .userInitiated)

    private init() {}

    // MARK: - 读取

    /// 请求缩略图。若有缓存则**同步立即回调**（哪怕图有点旧），过期的再在后台刷新一张。
    func thumbnail(for windowID: CGWindowID?,
                   maxAge: TimeInterval? = nil,
                   _ completion: @escaping (CGWindowID?, NSImage?) -> Void) {
        guard let windowID else { completion(nil, nil); return }
        let ttl = maxAge ?? refreshTTL

        if let entry = read(windowID) {
            completion(windowID, entry.image)
            guard Date().timeIntervalSince(entry.capturedAt) > ttl else { return }
            capture(windowID) { image in
                guard let image else { return }
                completion(windowID, image)
            }
            return
        }
        capture(windowID) { image in completion(windowID, image) }
    }

    /// 同步读缓存，不发起抓取（布局阶段需要知道宽高比时用）
    func cachedImage(for windowID: CGWindowID?) -> NSImage? {
        guard let windowID else { return nil }
        return read(windowID)?.image
    }

    /// 请求浏览器当前激活标签的缩略图：抓宿主窗口画面，并同时归档到该标签的独立缓存槽位。
    func activeTabThumbnail(windowID: CGWindowID?, tabKey: String,
                            _ completion: @escaping (NSImage?) -> Void) {
        guard let windowID else {
            completion(cachedTabImage(for: tabKey))
            return
        }
        thumbnail(for: windowID) { [weak self] _, image in
            if let image {
                self?.writeTab(image, for: tabKey)
                completion(image)
            } else {
                completion(self?.cachedTabImage(for: tabKey))
            }
        }
    }

    /// 读取浏览器后台标签的最近一次可见快照（不抓宿主窗口，防止被当前激活标签画面污染）。
    func cachedTabImage(for tabKey: String) -> NSImage? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = tabCache[tabKey] else { return nil }
        tabOrder.removeAll { $0 == tabKey }
        tabOrder.append(tabKey)
        return entry.image
    }

    /// 在确认某个浏览器标签正处于前台可见状态时，主动抓一张宿主窗口画面存入该标签名下。
    func captureTabSnapshot(windowID: CGWindowID?, forTabKey tabKey: String) {
        guard let windowID else { return }
        queue.async { [weak self] in
            guard let image = Self.captureBlocking(windowID) else { return }
            self?.write(image, for: windowID)
            self?.writeTab(image, for: tabKey)
        }
    }

    /// 切换离开当前激活标签前，把宿主窗口已有的缓存帧归档到该标签，避免未采样就被新标签覆盖。
    func preserveCurrentWindowImage(windowID: CGWindowID?, forTabKey tabKey: String) {
        guard let windowID else { return }
        lock.lock(); defer { lock.unlock() }
        guard let winEntry = cache[windowID] else { return }
        if let existing = tabCache[tabKey], existing.capturedAt >= winEntry.capturedAt {
            return
        }
        tabCache[tabKey] = winEntry
        tabOrder.removeAll { $0 == tabKey }
        tabOrder.append(tabKey)
    }

    func pruneTabThumbnails(keeping validKeys: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        tabCache = tabCache.filter { validKeys.contains($0.key) }
        tabOrder.removeAll { !validKeys.contains($0) }
    }

    func clearTabThumbnails() {
        lock.lock(); defer { lock.unlock() }
        tabCache.removeAll()
        tabOrder.removeAll()
    }

    // MARK: - 抓取

    private func capture(_ windowID: CGWindowID, _ completion: @escaping (NSImage?) -> Void) {
        queue.async { [weak self] in
            let image = Self.captureBlocking(windowID)
            if let image { self?.write(image, for: windowID) }
            DispatchQueue.main.async { completion(image) }
        }
    }

    /// 主动为某个窗口预热一张（供外部在窗口即将变化时调用）
    func prewarm(_ windowID: CGWindowID?) {
        guard let windowID else { return }
        queue.async { [weak self] in
            guard let image = Self.captureBlocking(windowID) else { return }
            self?.write(image, for: windowID)
        }
    }

    /// 批量后台预热当前已有窗口的缩略图（仅补齐尚未缓存的窗口，避免首次悬停 Dock 时出现占位图标闪变）。
    func prewarmMissing(_ windowIDs: [CGWindowID]) {
        guard !windowIDs.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            for wid in windowIDs {
                if self.read(wid) != nil { continue }
                if let image = Self.captureBlocking(wid) {
                    self.write(image, for: wid)
                }
            }
        }
    }

    private static func captureBlocking(_ windowID: CGWindowID) -> NSImage? {
        guard CGPreflightScreenCaptureAccess() else { return nil }

        // 优先走窗口服务器的后备存储：**最小化 / 其他 Space 的窗口也抓得到**，
        // 而 CGWindowListCreateImage 对这类窗口一律返回 nil。
        // 附带好处：返回名义分辨率而非 Retina 分辨率，内存约省 4 倍。
        if let cg = cgsCaptureWindow(windowID) {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }

        // 回退：私有 API 失效时（未来系统改动）仍能覆盖当前可见的窗口
        let fallback = CGWindowListCreateImage(.null, .optionIncludingWindow, windowID, [.boundsIgnoreFraming])
            ?? CGWindowListCreateImage(.null, .optionIncludingWindow, windowID, [])
        guard let fallback, fallback.width > 1, fallback.height > 1, !fallback.isBlank else { return nil }
        return NSImage(cgImage: fallback, size: NSSize(width: fallback.width, height: fallback.height))
    }

    // MARK: - 失效

    /// 窗口关闭 / 应用退出时调用。
    /// 注意最小化的窗口**不失效** —— 保留最小化前的最后一帧，那正是用户期望看到的画面。
    func invalidate(_ windowID: CGWindowID?) {
        guard let windowID else { return }
        lock.lock(); defer { lock.unlock() }
        cache.removeValue(forKey: windowID)
        order.removeAll { $0 == windowID }
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
        order.removeAll()
        tabCache.removeAll()
        tabOrder.removeAll()
    }

    var cacheCount: Int {
        lock.lock(); defer { lock.unlock() }
        return cache.count
    }

    // MARK: - 加锁存取

    private func read(_ windowID: CGWindowID) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = cache[windowID] else { return nil }
        order.removeAll { $0 == windowID }
        order.append(windowID)
        return entry
    }

    private func write(_ image: NSImage, for windowID: CGWindowID) {
        lock.lock(); defer { lock.unlock() }
        cache[windowID] = Entry(image: image, capturedAt: Date())
        order.removeAll { $0 == windowID }
        order.append(windowID)
        while order.count > capacity, let victim = order.first {
            order.removeFirst()
            cache.removeValue(forKey: victim)
        }
    }

    private func writeTab(_ image: NSImage, for tabKey: String) {
        lock.lock(); defer { lock.unlock() }
        tabCache[tabKey] = Entry(image: image, capturedAt: Date())
        tabOrder.removeAll { $0 == tabKey }
        tabOrder.append(tabKey)
        while tabOrder.count > tabCapacity, let victim = tabOrder.first {
            tabOrder.removeFirst()
            tabCache.removeValue(forKey: victim)
        }
    }
}
