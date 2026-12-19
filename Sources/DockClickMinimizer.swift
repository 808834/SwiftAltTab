import AppKit
import ApplicationServices

/// 鼠标事件都交给 Dock。按下时识别目标图标，松开且 Dock 处理完点击后才执行最小化；
/// 若首次点击正在激活应用或恢复窗口，动画期内再次点击同一图标会保留意图并在窗口可操作时立即执行。
final class DockClickMinimizer {
    // AppKit 全局监听只收到其他应用事件的副本，不能吞掉或改写系统的鼠标事件。
    static let mouseMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]
    static let repeatWindowNanoseconds: CGEventTimestamp = 1_200_000_000

    private var monitor: Any?
    private var workspaceObserver: NSObjectProtocol?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: Self.mouseMask) { [weak self] event in
            guard let cgEvent = event.cgEvent else { self?.cancel(); return }
            self?.handle(cgEvent.type, cgEvent)
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.handleAppActivated(app)
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        workspaceObserver = nil
        cancel()
    }

    private static let key = "minimizeOnDockClick"
    static var isEnabled = UserDefaults.standard.object(forKey: key) as? Bool ?? true {
        didSet { UserDefaults.standard.set(isEnabled, forKey: key) }
    }

    struct Press {
        let point: CGPoint
        let timestamp: CGEventTimestamp

        func accepts(_ location: CGPoint, time: CGEventTimestamp, flags: CGEventFlags) -> Bool {
            flags.intersection(HotkeyBinding.significant).isEmpty &&
                time >= timestamp && time - timestamp < 450_000_000 &&
                hypot(location.x - point.x, location.y - point.y) <= 5
        }
    }

    struct PendingActivation {
        enum Decision: Equatable {
            case wait
            case attempt
            case cancel
        }

        let previousPID: pid_t?
        private var activatedPID: pid_t?

        init(previousPID: pid_t?) {
            self.previousPID = previousPID
        }

        mutating func update(frontPID: pid_t?, matches: Bool) -> Decision {
            if matches {
                guard let frontPID else { return .cancel }
                if let activatedPID, activatedPID != frontPID { return .cancel }
                activatedPID = frontPID
                return .attempt
            }
            if activatedPID == nil, frontPID == previousPID {
                return .wait
            }
            return .cancel
        }
    }

    private struct PassThroughClick {
        let iconURL: URL
        let timestamp: CGEventTimestamp
    }

    private struct RepeatSession {
        let iconURL: URL
        var pending: PendingActivation
        var attemptInFlight = false
    }

    private enum RepeatAttemptOutcome {
        case minimized(CGWindowID)
        case notReady
        case blockedByModalOrFullscreen
    }

    static func isRepeat(previous: URL?, icon: URL, interval: CGEventTimestamp) -> Bool {
        guard let previous, interval < repeatWindowNanoseconds else { return false }
        return matchesIcon(subrole: kAXApplicationDockItemSubrole, icon: icon, app: previous)
    }

    static func expiryInterval(repeated: Bool) -> DispatchTimeInterval {
        .milliseconds(repeated ? 1200 : 350)
    }

    // 给 Dock 约一帧处理 mouseUp。若窗口确认较晚，不再叠加一次等待。
    static func dispatchTime(releasedAt: DispatchTime, readyAt: DispatchTime, repeated: Bool = false) -> DispatchTime? {
        guard readyAt < releasedAt + expiryInterval(repeated: repeated) else { return nil }
        return max(readyAt, releasedAt + .milliseconds(16))
    }

    // 以下状态只在主线程读写。取消后，旧的异步回调不能操作下一次点击的窗口。
    private var press: Press?
    private var generation = 0
    private var target: (pid: pid_t, window: AXUIElement, windowID: CGWindowID)?
    private var pendingPassThroughIcon: URL?
    private var repeatSession: RepeatSession?
    private var retryWorkItem: DispatchWorkItem?
    private var releasedAt: DispatchTime?
    private var releasedTimestamp: CGEventTimestamp?
    private var lastPassThrough: PassThroughClick?
    private var recentlyMinimized: (windowID: CGWindowID, time: DispatchTime)?

    func cancel() {
        clearActiveAttempt()
        lastPassThrough = nil
    }

    private func clearActiveAttempt() {
        generation &+= 1
        retryWorkItem?.cancel()
        retryWorkItem = nil
        press = nil
        target = nil
        pendingPassThroughIcon = nil
        repeatSession = nil
        releasedAt = nil
        releasedTimestamp = nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .leftMouseDown {
            let interruptedRepeat = (releasedAt != nil && repeatSession != nil)
            let prior = interruptedRepeat ? nil : lastPassThrough
            cancel()
            guard !interruptedRepeat,
                  Self.isEnabled,
                  event.flags.intersection(HotkeyBinding.significant).isEmpty,
                  Self.nearDockEdge(event.location),
                  ActiveConsoleSession.belongsToCurrentUser(requireConsole: true)
            else { return }

            let pressInfo = Press(point: event.location, timestamp: event.timestamp)
            press = pressInfo

            let frontApp = NSWorkspace.shared.frontmostApplication
            let frontPID = frontApp?.processIdentifier
            let frontURL = (frontApp?.isHidden == false) ? frontApp?.bundleURL : nil
            let frontCandidates: [(CGWindowID, AXUIElement)]
            if let frontPID, frontURL != nil {
                // 恢复/新建窗口时，应用本身可能已经在前台。单次点击只认按下时已展开的窗口。
                frontCandidates = WindowStore.shared.mru.compactMap { window in
                    guard window.pid == frontPID, !window.isMinimized, !window.isFullscreen,
                          let id = window.cgWindowID else { return nil }
                    return (id, window.axElement)
                }
            } else {
                frontCandidates = []
            }
            let runningURLs = NSWorkspace.shared.runningApplications.compactMap { app -> URL? in
                guard app.activationPolicy == .regular, !app.isTerminated else { return nil }
                return app.bundleURL
            }
            let ignoredWindowID: CGWindowID?
            if let recent = recentlyMinimized, DispatchTime.now() < recent.time + .milliseconds(600) {
                ignoredWindowID = recent.windowID
            } else {
                ignoredWindowID = nil
            }

            prepare(press: pressInfo,
                    prior: prior,
                    frontPID: frontPID,
                    frontURL: frontURL,
                    frontCandidates: frontCandidates,
                    runningURLs: runningURLs,
                    ignoredWindowID: ignoredWindowID)
            return
        }
        guard type != .rightMouseDown else { cancel(); return }
        guard let press else { return }
        guard press.accepts(event.location, time: event.timestamp, flags: event.flags)
        else { cancel(); return }
        guard type == .leftMouseUp else { return }
        self.press = nil
        releasedAt = .now()
        releasedTimestamp = event.timestamp
        if target != nil {
            minimizeWhenReady()
        } else if repeatSession != nil {
            scheduleRepeatAttemptIfReleased()
        } else if pendingPassThroughIcon != nil {
            recordPassThroughIfReleased()
        }
    }

    private func handleAppActivated(_ app: NSRunningApplication?) {
        if var session = repeatSession {
            let front = app ?? NSWorkspace.shared.frontmostApplication
            let matches = Self.frontAppMatches(front, iconURL: session.iconURL)
            switch session.pending.update(frontPID: front?.processIdentifier, matches: matches) {
            case .cancel:
                cancel()
            case .wait:
                repeatSession = session
            case .attempt:
                repeatSession = session
                if releasedAt != nil, !session.attemptInFlight {
                    scheduleRepeatAttemptIfReleased()
                }
            }
            return
        }
        if let pass = lastPassThrough,
           let url = app?.bundleURL,
           !Self.matchesIcon(subrole: kAXApplicationDockItemSubrole, icon: pass.iconURL, app: url) {
            lastPassThrough = nil
        }
    }

    private func recordPassThroughIfReleased() {
        guard let releasedTimestamp, let iconURL = pendingPassThroughIcon else { return }
        recentlyMinimized = nil
        clearActiveAttempt()
        lastPassThrough = PassThroughClick(iconURL: iconURL, timestamp: releasedTimestamp)
    }

    private func minimizeWhenReady() {
        guard let releasedAt, let (pid, window, windowID) = target else { return }
        guard let deadline = Self.dispatchTime(releasedAt: releasedAt, readyAt: .now()) else {
            Log.write("Dock 最小化：窗口确认超过 350 ms，跳过过期点击")
            cancel()
            return
        }
        let expiry = releasedAt + Self.expiryInterval(repeated: false)
        let currentGeneration = generation
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, self.generation == currentGeneration else { return }
            guard Self.isEnabled, DispatchTime.now() < expiry,
                  ActiveConsoleSession.belongsToCurrentUser(requireConsole: true),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            else {
                self.cancel()
                return
            }
            self.cancel()
            AXWorker.shared.queue.async { [weak self] in
                let sent = DispatchTime.now()
                guard sent < expiry else { return }
                let success = window.setAttribute(kAXMinimizedAttribute, true)
                let finished = DispatchTime.now()
                if success {
                    DispatchQueue.main.async {
                        self?.recentlyMinimized = (windowID, finished)
                    }
                }
                if !success || finished >= releasedAt + .milliseconds(100) {
                    let waitMS = (sent.uptimeNanoseconds - releasedAt.uptimeNanoseconds) / 1_000_000
                    let axMS = (finished.uptimeNanoseconds - sent.uptimeNanoseconds) / 1_000_000
                    Log.write("Dock 最小化：抬手到请求 \(waitMS) ms，AX 调用 \(axMS) ms，成功 \(success)")
                }
            }
        }
    }

    private func scheduleRepeatAttemptIfReleased(delay: DispatchTimeInterval? = nil) {
        guard let releasedAt, repeatSession != nil else { return }
        retryWorkItem?.cancel()
        retryWorkItem = nil

        let desiredReady = delay.map { DispatchTime.now() + $0 } ?? .now()
        guard let deadline = Self.dispatchTime(releasedAt: releasedAt, readyAt: desiredReady, repeated: true) else {
            Log.write("Dock 延后最小化：等待动画超时，放弃过期请求")
            cancel()
            return
        }
        let currentGeneration = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == currentGeneration else { return }
            self.pollRepeatSession()
        }
        retryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: item)
    }

    private func pollRepeatSession() {
        retryWorkItem?.cancel()
        retryWorkItem = nil

        guard let releasedAt, var session = repeatSession else { return }
        guard Self.isEnabled, ActiveConsoleSession.belongsToCurrentUser(requireConsole: true) else {
            cancel()
            return
        }
        guard !session.attemptInFlight else { return }

        let expiry = releasedAt + Self.expiryInterval(repeated: true)
        guard DispatchTime.now() < expiry else {
            Log.write("Dock 延后最小化：等待动画超时，放弃过期请求")
            cancel()
            return
        }

        let front = NSWorkspace.shared.frontmostApplication
        let frontPID = front?.processIdentifier
        let matches = Self.frontAppMatches(front, iconURL: session.iconURL)

        switch session.pending.update(frontPID: frontPID, matches: matches) {
        case .cancel:
            cancel()
        case .wait:
            repeatSession = session
            scheduleRepeatAttemptIfReleased(delay: .milliseconds(35))
        case .attempt:
            guard let pid = frontPID else { cancel(); return }
            session.attemptInFlight = true
            repeatSession = session
            let fallbackElements = WindowStore.shared.mru
                .filter { $0.pid == pid && !$0.isFullscreen }
                .map(\.axElement)
            let currentGeneration = generation
            AXWorker.shared.queue.async { [weak self] in
                let sent = DispatchTime.now()
                guard sent < expiry else {
                    DispatchQueue.main.async {
                        guard let self, self.generation == currentGeneration else { return }
                        self.cancel()
                    }
                    return
                }
                let outcome = Self.tryMinimizeRestoredWindow(
                    pid: pid,
                    fallbackElements: fallbackElements,
                    expiry: expiry
                )
                let finished = DispatchTime.now()
                DispatchQueue.main.async {
                    guard let self, self.generation == currentGeneration else { return }
                    switch outcome {
                    case .minimized(let windowID):
                        let totalMS = (finished.uptimeNanoseconds - releasedAt.uptimeNanoseconds) / 1_000_000
                        let axMS = (finished.uptimeNanoseconds - sent.uptimeNanoseconds) / 1_000_000
                        if totalMS >= 100 {
                            Log.write("Dock 延后最小化：抬手到完成 \(totalMS) ms，AX 调用 \(axMS) ms")
                        }
                        self.recentlyMinimized = (windowID, finished)
                        self.cancel()
                    case .blockedByModalOrFullscreen:
                        self.cancel()
                    case .notReady:
                        guard var current = self.repeatSession else { return }
                        current.attemptInFlight = false
                        self.repeatSession = current
                        self.scheduleRepeatAttemptIfReleased(delay: .milliseconds(40))
                    }
                }
            }
        }
    }

    private static func frontAppMatches(_ app: NSRunningApplication?, iconURL: URL) -> Bool {
        guard let app, !app.isHidden, let url = app.bundleURL else { return false }
        return matchesIcon(subrole: kAXApplicationDockItemSubrole, icon: iconURL, app: url)
    }

    /// 仅粗筛底部及左右边缘，涵盖自动隐藏、放大和副屏。最终必须命中真实 Dock 应用图标。
    static func nearDockEdge(_ point: CGPoint) -> Bool {
        guard let primary = NSScreen.screens.first else { return false }
        let p = CGPoint(x: point.x, y: primary.frame.maxY - point.y)
        return NSScreen.screens.contains {
            let f = $0.frame
            return f.contains(p) && min(p.x - f.minX, f.maxX - p.x, p.y - f.minY) <= 160
        }
    }

    static func matchesIcon(subrole: String?, icon: URL?, app: URL) -> Bool {
        guard subrole == kAXApplicationDockItemSubrole,
              let icon, icon.isFileURL else { return false }
        return icon.standardizedFileURL.path == app.standardizedFileURL.path
    }

    private static func dockApplicationIcon(at point: CGPoint) -> (ownerPID: pid_t, url: URL)? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y),
                                               &hit) == .success, let item = hit else { return nil }
        item.setMessagingTimeout(0.25)
        guard item.stringAttribute(kAXRoleAttribute) == kAXDockItemRole,
              let url = item.axURL,
              matchesIcon(subrole: item.stringAttribute(kAXSubroleAttribute), icon: url, app: url),
              let owner = item.processID
        else { return nil }
        return (owner, url)
    }

    // 焦点指向对话框或新窗口时不能改动其他窗口。仅缺失焦点时按当前桌面层级兜底。
    static func select(_ ids: [CGWindowID], focused: CGWindowID?, screen: SpaceProbe.Result) -> CGWindowID? {
        let visible = ids.filter { screen.levels[$0] == 0 && screen.onScreenIDs.contains($0) }
        if let focused { return visible.contains(focused) ? focused : nil }
        return visible.min { (screen.zOrder[$0] ?? .max) < (screen.zOrder[$1] ?? .max) }
    }

    private static func resolveImmediateWindow(
        pid: pid_t,
        candidates: [(CGWindowID, AXUIElement)],
        ignoring ignoredWindowID: CGWindowID?
    ) -> (pid: pid_t, window: AXUIElement, windowID: CGWindowID)? {
        let filtered = candidates.filter { $0.0 != ignoredWindowID }
        guard !filtered.isEmpty else { return nil }
        let screen = SpaceProbe.onScreenBlocking()
        let app = AXUIElementCreateApplication(pid)
        app.setMessagingTimeout(0.25)
        let focused = app.elementAttribute(kAXFocusedWindowAttribute)
            ?? app.elementAttribute(kAXMainWindowAttribute)
        let focusedID = focused?.cgWindowID
        guard focused == nil || focusedID != nil,
              let id = Self.select(filtered.map(\.0), focused: focusedID, screen: screen),
              let window = focused ?? filtered.first(where: { $0.0 == id })?.1,
              window.boolAttribute(kAXMinimizedAttribute) == false,
              window.boolAttribute(kAXFullScreenAttributeName) != true
        else { return nil }
        return (pid, window, id)
    }

    private static func tryMinimizeRestoredWindow(
        pid: pid_t,
        fallbackElements: [AXUIElement],
        expiry: DispatchTime
    ) -> RepeatAttemptOutcome {
        let screen = SpaceProbe.onScreenBlocking()
        let app = AXUIElementCreateApplication(pid)
        app.setMessagingTimeout(0.25)

        let focused = app.elementAttribute(kAXFocusedWindowAttribute)
            ?? app.elementAttribute(kAXMainWindowAttribute)
        var focusedSnapshot: AXWindowSnapshot?
        if let focused {
            focused.setMessagingTimeout(0.25)
            let snap = AXWindowSnapshot.capture(focused)
            if snap.fullscreen {
                return .blockedByModalOrFullscreen
            }
            focusedSnapshot = snap
        }

        var rawElements: [AXUIElement] = []
        if let focused { rawElements.append(focused) }
        for element in app.axWindows() ?? [] where !rawElements.contains(element) {
            rawElements.append(element)
        }
        for fallback in fallbackElements where !rawElements.contains(fallback) {
            rawElements.append(fallback)
        }

        var candidates: [(CGWindowID, AXUIElement)] = []
        var seenIDs = Set<CGWindowID>()
        for element in rawElements {
            element.setMessagingTimeout(0.25)
            let snapshot: AXWindowSnapshot
            if let focused, element == focused, let focusedSnapshot {
                snapshot = focusedSnapshot
            } else {
                guard let wid = element.cgWindowID,
                      screen.levels[wid] == 0,
                      screen.onScreenIDs.contains(wid) else { continue }
                snapshot = AXWindowSnapshot.capture(element)
            }
            guard let wid = snapshot.windowID,
                  screen.levels[wid] == 0,
                  screen.onScreenIDs.contains(wid),
                  seenIDs.insert(wid).inserted else { continue }
            if snapshot.fullscreen {
                if focused == element { return .blockedByModalOrFullscreen }
                continue
            }
            guard WindowFilter.accepts(snapshot), !snapshot.minimized else { continue }
            candidates.append((wid, element))
        }

        let focusedID: CGWindowID?
        if let focusedSnapshot {
            if focusedSnapshot.minimized {
                return .notReady
            }
            guard let id = focusedSnapshot.windowID else { return .notReady }
            if screen.onScreenIDs.contains(id) {
                let isModalOrFloating = screen.levels[id] != 0 ||
                    (focusedSnapshot.role == kAXWindowRole &&
                     focusedSnapshot.subrole != kAXStandardWindowSubrole &&
                     !focusedSnapshot.hasMinimizeButton)
                if isModalOrFloating {
                    return .blockedByModalOrFullscreen
                }
                if !candidates.contains(where: { $0.0 == id }) {
                    return .notReady
                }
                focusedID = id
            } else {
                focusedID = nil
            }
        } else {
            focusedID = nil
        }

        guard let targetID = Self.select(candidates.map(\.0), focused: focusedID, screen: screen),
              let window = (focusedID == targetID ? focused : nil)
                  ?? candidates.first(where: { $0.0 == targetID })?.1
        else {
            return .notReady
        }

        guard DispatchTime.now() < expiry,
              window.boolAttribute(kAXMinimizedAttribute) == false,
              window.boolAttribute(kAXFullScreenAttributeName) != true
        else {
            return .notReady
        }

        return window.setAttribute(kAXMinimizedAttribute, true) ? .minimized(targetID) : .notReady
    }

    private func prepare(
        press: Press,
        prior: PassThroughClick?,
        frontPID: pid_t?,
        frontURL: URL?,
        frontCandidates: [(CGWindowID, AXUIElement)],
        runningURLs: [URL],
        ignoredWindowID: CGWindowID?
    ) {
        let currentGeneration = generation
        AXWorker.shared.queue.async { [weak self] in
            guard let dockIcon = Self.dockApplicationIcon(at: press.point) else {
                DispatchQueue.main.async {
                    guard let self, self.generation == currentGeneration else { return }
                    self.cancel()
                }
                return
            }

            let interval = press.timestamp >= (prior?.timestamp ?? 0)
                ? press.timestamp - (prior?.timestamp ?? 0) : .max
            let repeated = Self.isRepeat(previous: prior?.iconURL, icon: dockIcon.url, interval: interval)

            var immediateWindow: (pid: pid_t, window: AXUIElement, windowID: CGWindowID)?
            if !repeated, let frontPID, let frontURL, !frontCandidates.isEmpty,
               Self.matchesIcon(subrole: kAXApplicationDockItemSubrole, icon: dockIcon.url, app: frontURL) {
                immediateWindow = Self.resolveImmediateWindow(
                    pid: frontPID,
                    candidates: frontCandidates,
                    ignoring: ignoredWindowID
                )
            }

            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                guard NSRunningApplication(processIdentifier: dockIcon.ownerPID)?.bundleIdentifier == "com.apple.dock"
                else {
                    self.cancel()
                    return
                }

                if repeated {
                    self.repeatSession = RepeatSession(
                        iconURL: dockIcon.url,
                        pending: PendingActivation(previousPID: frontPID)
                    )
                    self.scheduleRepeatAttemptIfReleased()
                } else if let immediateWindow {
                    self.target = immediateWindow
                    self.minimizeWhenReady()
                } else if runningURLs.contains(where: {
                    Self.matchesIcon(subrole: kAXApplicationDockItemSubrole, icon: dockIcon.url, app: $0)
                }) {
                    self.pendingPassThroughIcon = dockIcon.url
                    self.recordPassThroughIfReleased()
                } else {
                    self.cancel()
                }
            }
        }
    }
}
