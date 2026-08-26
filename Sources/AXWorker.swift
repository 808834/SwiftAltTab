import ApplicationServices
import Foundation

/// AX 调用的线程基础设施。
///
/// 两个职责：
/// 1. **AXObserver 的 run loop 宿主**。AXObserver 的回调只在注册了它 run loop source 的那条线程上
///    派发。挂主 run loop 最省事，但回调里一旦读到某个卡死 app 的属性，整个 UI 就僵住。
///    因此用一条专用线程隔离。
/// 2. **并发枚举队列**。每个 app 一个任务并行跑，一个 app 卡住不影响其他 app。
final class AXWorker {
    static let shared = AXWorker()

    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private let ready = DispatchSemaphore(value: 0)

    /// 批量枚举用的并发队列
    let queue = DispatchQueue(label: "com.swiftalttab.ax",
                              qos: .userInitiated, attributes: .concurrent)

    private init() {}

    func start() {
        guard thread == nil else { return }
        let t = Thread { [weak self] in
            guard let self else { return }
            self.runLoop = CFRunLoopGetCurrent()
            // 挂一个空 Mach port 保活：run loop 没有任何 input source 时 run() 会立刻返回
            RunLoop.current.add(NSMachPort(), forMode: .default)
            self.ready.signal()   // 与下面的 wait() 构成 happens-before，runLoop 的写入对调用方可见
            while !Thread.current.isCancelled {
                RunLoop.current.run(mode: .default, before: .distantFuture)
            }
        }
        t.name = "com.swiftalttab.ax"
        t.qualityOfService = .userInitiated
        t.start()
        thread = t
        ready.wait()              // 等 run loop 就绪，之后 attach() 才安全
    }

    /// 把闭包排到 AX 线程执行（不阻塞调用方）
    func async(_ block: @escaping () -> Void) {
        guard let rl = runLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    func attach(_ observer: AXObserver) {
        async {
            CFRunLoopAddSource(CFRunLoopGetCurrent(),
                               AXObserverGetRunLoopSource(observer), .defaultMode)
        }
    }

    func detach(_ observer: AXObserver) {
        async {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(),
                                  AXObserverGetRunLoopSource(observer), .defaultMode)
        }
    }

    // MARK: - 并发枚举 + 整轮硬超时

    /// 并发跑 `tasks`，整轮最多等 `budget` 秒；超时后带着已完成的部分返回，主线程永不阻塞。
    ///
    /// 这是三层防阻塞的第三层：
    /// 1. 单次 AX 调用 —— `setMessagingTimeout(0.25)`
    /// 2. 单个 app —— 各自一个并发任务，互不干扰
    /// 3. 整轮 —— 这里的 `DispatchGroup.wait(timeout:)` 硬墙
    static func runConcurrently<Key: Hashable, Value>(
        _ tasks: [(key: Key, work: () -> Value)],
        budget: TimeInterval = 0.35,
        completion: @escaping ([Key: Value]) -> Void
    ) {
        guard !tasks.isEmpty else { DispatchQueue.main.async { completion([:]) }; return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = runConcurrentlyBlocking(tasks, budget: budget)
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// 同步版本。**绝不能在主线程调用**（CLI 诊断模式除外，那时没有 UI 可卡）。
    static func runConcurrentlyBlocking<Key: Hashable, Value>(
        _ tasks: [(key: Key, work: () -> Value)],
        budget: TimeInterval = 0.35
    ) -> [Key: Value] {
        guard !tasks.isEmpty else { return [:] }

        let group = DispatchGroup()
        let lock = NSLock()
        var result: [Key: Value] = [:]

        for task in tasks {
            group.enter()
            shared.queue.async {
                let value = task.work()
                lock.lock(); result[task.key] = value; lock.unlock()
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + budget)   // 超时就带着已完成的部分走
        lock.lock(); defer { lock.unlock() }
        return result
    }
}
