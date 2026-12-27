import AppKit
import ApplicationServices

/// 命令行诊断工具。
///
/// `--diagnose` 的用途：在信任过滤规则之前先**实测**每个 app 的每个 AX 窗口的
/// role / subrole / level，用真实数据校验 `WindowFilter` 的常量选得对不对。
enum Diagnostics {

    static func dockTest() {
        typealias Dock = DockClickMinimizer
        var failures = 0
        func expect(_ condition: Bool, _ name: String) {
            print("\(condition ? "✓" : "❌") \(name)")
            if !condition { failures += 1 }
        }
        let keyboard = NSEvent.EventTypeMask(rawValue: EventTapHotkeyEngine.keyboardMask)
        expect(keyboard == [.keyDown, .keyUp, .flagsChanged], "可拦截事件的监听器只接收键盘事件")
        expect(Dock.mouseMask.intersection(keyboard).isEmpty && Dock.mouseMask.contains(.leftMouseDown),
               "Dock 观察器与键盘事件隔离")
        let up = DispatchTime.now()
        expect(Dock.dispatchTime(releasedAt: up, readyAt: up) == up + .milliseconds(16),
               "窗口已确认时，抬手后只等待一帧")
        let late = up + .milliseconds(60)
        expect(Dock.dispatchTime(releasedAt: up, readyAt: late) == late, "窗口稍晚确认时立即派发")
        expect(Dock.dispatchTime(releasedAt: up, readyAt: up + .milliseconds(350)) == nil,
               "不补发已经过期的最小化请求")
        let press = Dock.Press(point: .zero, timestamp: 100)
        expect(press.accepts(CGPoint(x: 2, y: 2), time: 90_000_100, flags: []), "短按允许轻微移动")
        expect(!press.accepts(.zero, time: 500_000_100, flags: []), "忽略长按")
        expect(!press.accepts(CGPoint(x: 7, y: 0), time: 1000, flags: []), "忽略拖动")
        for flag: CGEventFlags in [.maskCommand, .maskAlternate, .maskShift, .maskControl] {
            expect(!press.accepts(.zero, time: 1000, flags: flag), "忽略修饰键 \(flag.rawValue)")
        }
        let app = URL(fileURLWithPath: "/Applications/Test.app")
        let other = URL(fileURLWithPath: "/Other/Test.app")
        expect(!Dock.isRepeat(previous: nil, icon: app, interval: 0), "首次恢复不产生延后最小化")
        expect(Dock.isRepeat(previous: app, icon: app, interval: 90_000_000), "动画中再点同一图标保留请求")
        expect(!Dock.isRepeat(previous: other, icon: app, interval: 90_000_000), "不同图标不合并")
        expect(!Dock.isRepeat(previous: app, icon: app, interval: 1_500_000_000), "过期点击不合并")
        var pending = Dock.PendingActivation(previousPID: 10)
        expect(pending.update(frontPID: 10, matches: false) == .wait, "第二次点击时原应用仍在前台")
        expect(pending.update(frontPID: 20, matches: true) == .attempt, "目标刚到前台就尝试最小化")
        expect(pending.update(frontPID: 20, matches: true) == .attempt, "恢复中可对同一进程重试")
        expect(pending.update(frontPID: 10, matches: false) == .cancel, "切回原应用时立即取消")
        var interrupted = Dock.PendingActivation(previousPID: 10)
        expect(interrupted.update(frontPID: 30, matches: false) == .cancel, "等待期间切到第三个应用取消")
        expect(Dock.dispatchTime(releasedAt: up, readyAt: up + .milliseconds(700), repeated: true) != nil,
               "动画超过原来的 350 ms 时仍响应第二次点击")
        expect(Dock.dispatchTime(releasedAt: up, readyAt: up + .milliseconds(1200), repeated: true) == nil,
               "动画等待有上限")
        func matches(_ url: URL?, _ subrole: String = kAXApplicationDockItemSubrole) -> Bool {
            Dock.matchesIcon(subrole: subrole, icon: url, app: app)
        }
        expect(matches(app), "前台应用图标")
        expect(!matches(URL(fileURLWithPath: "/Other/Test.app")), "同名不同路径的应用仅激活")
        expect(!matches(nil) && !matches(app, "AXMinimizedWindowDockItem"), "忽略未知图标和窗口缩略图")
        let screen = SpaceProbe.Result(onScreenIDs: [1, 2, 3], levels: [1: 0, 2: 0, 3: 8],
                                       zOrder: [1: 3, 2: 2, 3: 1])
        expect(Dock.select([1, 2], focused: 1, screen: screen) == 1, "优先聚焦窗口")
        expect(Dock.select([1, 2, 3], focused: nil, screen: screen) == 2, "缺少焦点时按层级选普通窗口")
        expect(Dock.select([1, 2], focused: 3, screen: screen) == nil, "焦点在弹窗时不动主窗口")
        expect(Dock.select([4], focused: nil, screen: screen) == nil, "忽略其他桌面的窗口")
        expect(Dock.select([], focused: 1, screen: screen) == nil, "没有展开窗口时允许恢复")

        // Dock 悬停并列预览几何、走廊与匹配回归测试
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 74, width: 1512, height: 870)
        expect(DockPreviewLayout.detectEdge(iconRect: CGRect(x: 720, y: 12, width: 52, height: 52),
                                            screenFrame: display) == .bottom, "识别底部 Dock")
        expect(DockPreviewLayout.detectEdge(iconRect: CGRect(x: 10, y: 460, width: 52, height: 52),
                                            screenFrame: display) == .left, "识别左侧 Dock")
        expect(DockPreviewLayout.detectEdge(iconRect: CGRect(x: 1450, y: 460, width: 52, height: 52),
                                            screenFrame: display) == .right, "识别右侧 Dock")

        let row3 = DockPreviewLayout.computeRow(aspects: [1.6, 1.6, 0.8], maxContentWidth: 1400)
        expect(row3.cardSizes.count == 3 && !row3.needsHorizontalScroll
               && row3.thumbHeight == DockPreviewLayout.defaultThumbHeight,
               "多窗口常规数量按原始高度水平并列")
        let expectedRow3W = row3.cardSizes.reduce(0) { $0 + $1.width } + DockPreviewLayout.cardSpacing * 2
        expect(abs(row3.contentWidth - expectedRow3W) < 0.5, "并列总宽度等于各卡片宽度与间距之和")

        let row7 = DockPreviewLayout.computeRow(aspects: Array(repeating: 1.6, count: 7), maxContentWidth: 1200)
        expect(!row7.needsHorizontalScroll
               && row7.thumbHeight < DockPreviewLayout.defaultThumbHeight
               && row7.thumbHeight >= DockPreviewLayout.minThumbHeight
               && row7.contentWidth <= 1200,
               "窗口较多时等比缩小以维持单行完整并列")

        let row16 = DockPreviewLayout.computeRow(aspects: Array(repeating: 1.6, count: 16), maxContentWidth: 1200)
        expect(row16.needsHorizontalScroll
               && row16.thumbHeight == DockPreviewLayout.minThumbHeight
               && row16.viewportWidth == 1200,
               "窗口极多时触底最小尺寸并启用横向滚动")

        let centerIcon = CGRect(x: 730, y: 12, width: 52, height: 52)
        let widePanel = DockPreviewLayout.panelFrame(panelSize: CGSize(width: 720, height: 193),
                                                     iconRect: centerIcon,
                                                     screenFrame: display,
                                                     visibleFrame: visible,
                                                     edge: .bottom)
        expect(abs(widePanel.midX - centerIcon.midX) <= 1
               && widePanel.minY == centerIcon.maxY + DockPreviewLayout.bottomGap,
               "底部 Dock 预览面板居中对齐于图标上方")

        let cornerIcon = CGRect(x: 28, y: 12, width: 52, height: 52)
        let clampedPanel = DockPreviewLayout.panelFrame(panelSize: CGSize(width: 720, height: 193),
                                                        iconRect: cornerIcon,
                                                        screenFrame: display,
                                                        visibleFrame: visible,
                                                        edge: .bottom)
        expect(clampedPanel.minX >= display.minX + DockPreviewLayout.screenMargin,
               "靠边图标的多窗口宽面板自动贴边夹紧不越屏")

        // 从 52pt 窄图标斜向移往 720pt 宽面板最右侧卡片的连线中点必须位于安全走廊内
        let diagonalMid = CGPoint(x: (centerIcon.midX + widePanel.maxX - 30) / 2,
                                  y: (centerIcon.midY + widePanel.minY) / 2)
        expect(DockPreviewLayout.isInsideCorridor(point: diagonalMid,
                                                  iconRect: centerIcon,
                                                  panelFrame: widePanel,
                                                  edge: .bottom),
               "斜向移往并列最外侧窗口卡片时不脱离悬停走廊")
        let neighborDockPoint = CGPoint(x: centerIcon.maxX + 60, y: centerIcon.midY)
        expect(!DockPreviewLayout.isInsideCorridor(point: neighborDockPoint,
                                                   iconRect: centerIcon,
                                                   panelFrame: widePanel,
                                                   edge: .bottom),
               "沿 Dock 横向滑到相邻图标时不误判为当前图标走廊")

        let runningApps: [DockAppMatcher.AppDescriptor] = [
            .init(pid: 101, standardizedPath: "/Applications/Demo.app",
                  resolvedPath: "/Applications/Demo.app",
                  bundleIdentifier: "com.example.demo", localizedName: "Demo"),
            .init(pid: 102, standardizedPath: "/Users/test/build/Demo.app",
                  resolvedPath: "/Users/test/build/Demo.app",
                  bundleIdentifier: "com.example.demo", localizedName: "Demo"),
            .init(pid: 103, standardizedPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app",
                  resolvedPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app",
                  bundleIdentifier: "com.apple.Safari", localizedName: "Safari"),
            .init(pid: 104, standardizedPath: "/System/Library/CoreServices/Finder.app",
                  resolvedPath: "/System/Library/CoreServices/Finder.app",
                  bundleIdentifier: "com.apple.finder", localizedName: "访达"),
        ]
        let demoIcon = DockIconIdentity(url: URL(fileURLWithPath: "/Applications/Demo.app"),
                                        bundleIdentifier: "com.example.demo", title: "Demo")
        expect(DockAppMatcher.matchingPIDs(for: demoIcon, in: runningApps) == [101],
               "同名多副本应用优先按精确路径隔离")
        let safariIcon = DockIconIdentity(
            url: URL(fileURLWithPath: "/Applications/Safari.app"),
            bundleIdentifier: "com.apple.Safari",
            title: "Safari",
            resolvedPathOverride: "/Applications/Safari.app"
        )
        expect(DockAppMatcher.matchingPIDs(for: safariIcon, in: runningApps) == [103],
               "Cryptex 系统应用可通过 BundleID 兜底匹配")
        let finderIcon = DockIconIdentity(url: nil, bundleIdentifier: nil, title: "访达")
        expect(DockAppMatcher.matchingPIDs(for: finderIcon, in: runningApps) == [104],
               "无 URL 的访达图标可按本地化标题匹配")

        expect(DockPreviewLayout.flyoutOffset(for: .bottom, distance: 16) == CGPoint(x: 0, y: -16)
               && DockPreviewLayout.flyoutOffset(for: .left, distance: 16) == CGPoint(x: -16, y: 0)
               && DockPreviewLayout.flyoutOffset(for: .right, distance: 16) == CGPoint(x: 16, y: 0),
               "入场与退场动画偏移朝向对应 Dock 边缘")
        let slideRight = DockPreviewLayout.switchContentOffset(
            from: CGRect(x: 200, y: 98, width: 240, height: 190),
            to: CGRect(x: 520, y: 98, width: 460, height: 190),
            edge: .bottom,
            distance: 16
        )
        let slideLeft = DockPreviewLayout.switchContentOffset(
            from: CGRect(x: 520, y: 98, width: 460, height: 190),
            to: CGRect(x: 200, y: 98, width: 240, height: 190),
            edge: .bottom,
            distance: 16
        )
        expect(slideRight == CGPoint(x: 16, y: 0) && slideLeft == CGPoint(x: -16, y: 0),
               "跨图标切换时内容顺应移动方向滑入")

        if failures > 0 { exit(1) }
    }

    // MARK: - --diagnose

    static func diagnose() {
        guard requireAccessibility() else { return }

        AXWorker.shared.start()
        let probe = SpaceProbe.probeForDiagnostics()
        let apps = regularApps()
        let results = observeAll(apps)

        print("=== SwiftAltTab AX 诊断 ===")
        print("辅助功能: 已授权    屏幕录制: \(Permissions.screenRecordingGranted ? "已授权" : "未授权")")
        print("常规应用: \(apps.count) 个\n")

        var total = 0, kept = 0, noWindowID = 0
        for app in apps {
            guard let snapshots = results[app.processIdentifier] else {
                print("\(app.localizedName ?? "?") [pid \(app.processIdentifier)]  ⏱ AX 超时，已跳过\n")
                continue
            }
            guard !snapshots.isEmpty else { continue }
            let accepted = Set(WindowFilter.apply(snapshots, levels: probe.levels).map(\.element))

            print("\(app.localizedName ?? "?") [pid \(app.processIdentifier)]  \(snapshots.count) 个 AX 窗口")
            for s in snapshots {
                total += 1
                if s.windowID == nil { noWindowID += 1 }
                if accepted.contains(s.element) { kept += 1 }

                let mark = accepted.contains(s.element) ? "✓" : "✗"
                let subrole = (s.subrole ?? "nil").replacingOccurrences(of: "AX", with: "")
                let level = s.windowID.flatMap { probe.levels[$0] }
                let flags = [s.minimized ? "最小化" : nil, s.fullscreen ? "全屏" : nil,
                             s.viaBruteForce ? "补发现" : nil,
                             s.hasMinimizeButton ? "有最小化钮" : nil,
                             s.hasCloseButton ? "有关闭钮" : nil]
                    .compactMap { $0 }.joined(separator: ",")
                let title = s.title.isEmpty ? "（无标题）" : s.title
                print("  \(mark) \(subrole.padded(15))"
                    + " lv=\((level.map(String.init) ?? "—").padded(3))"
                    + " wid=\((s.windowID.map(String.init) ?? "—").padded(7))"
                    + " \("\(Int(s.frame.width))×\(Int(s.frame.height))".padded(11))"
                    + " \(flags.padded(34))\(title)")
            }
            print("")
        }

        let coverage = total > 0 ? (total - noWindowID) * 100 / total : 0
        let bruteForced = results.values.flatMap { $0 }.filter(\.viaBruteForce).count
        print("—— 汇总 ——")
        print("AX 窗口总数        : \(total)   （其中 \(bruteForced) 个不在 kAXWindows 列表里，靠暴力枚举补发现 —— 通常在其他 Space）")
        print("通过过滤（✓）      : \(kept)")
        print("被过滤掉（✗）      : \(total - kept)")
        print("取不到 CGWindowID  : \(noWindowID)   （私有 API 覆盖率 \(coverage)%）")
    }

    // MARK: - --list

    static func list() {
        guard requireAccessibility() else { return }

        AXWorker.shared.start()
        let probe = SpaceProbe.probeForDiagnostics()
        let apps = regularApps()
        let results = observeAll(apps)

        var total = 0
        var shown: [(NSRunningApplication, [AXWindowSnapshot])] = []
        for app in apps {
            let kept = WindowFilter.apply(results[app.processIdentifier] ?? [], levels: probe.levels)
            guard !kept.isEmpty else { continue }
            shown.append((app, kept))
            total += kept.count
        }

        print("共 \(shown.count) 个应用、\(total) 个窗口")
        for (app, snapshots) in shown {
            print("\(app.localizedName ?? "?") [pid \(app.processIdentifier)] (\(snapshots.count) 个窗口):")
            for s in snapshots {
                let onCurrentSpace = s.windowID.map { probe.onScreenIDs.contains($0) } ?? true
                let state: String
                if s.minimized { state = "  （已最小化）" }
                else if app.isHidden { state = "  （应用已隐藏）" }
                else if !onCurrentSpace { state = s.viaBruteForce ? "  （其他空间，补发现）" : "  （其他空间）" }
                else { state = "" }
                print("  • \(s.title.isEmpty ? "（无标题）" : s.title)"
                    + "   \(Int(s.frame.width))×\(Int(s.frame.height))"
                    + "  wid=\(s.windowID.map(String.init) ?? "—")\(state)")
            }
        }
    }

    // MARK: - --captest（对比两种截图方式对各类窗口的效果）

    /// 结果同时写到文件 —— 通过 `open --args --captest` 启动时 stdout 是看不到的，
    /// 而只有走 LaunchServices 启动，进程才拿得到屏幕录制权限。
    static let capTestLogPath = Log.directory + "/captest.txt"
    private static var capTestBuffer = ""
    private static func out(_ line: String) {
        print(line)
        capTestBuffer += line + "\n"
    }

    static func capTest() {
        guard requireAccessibility() else { return }

        AXWorker.shared.start()
        let probe = SpaceProbe.probeForDiagnostics()
        let apps = regularApps()
        let results = observeAll(apps)

        out("=== 截图能力实测 ===")
        out("屏幕录制: \(Permissions.screenRecordingGranted ? "已授权" : "未授权")\n")
        out("状态        wid      CGWindowListCreateImage    CGSHWCaptureWindowList     窗口")
        out(String(repeating: "-", count: 100))

        var cgOK = 0, cgsOK = 0, total = 0
        for app in apps {
            for s in WindowFilter.apply(results[app.processIdentifier] ?? [], levels: probe.levels) {
                guard let wid = s.windowID else { continue }
                total += 1
                let onCurrentSpace = probe.onScreenIDs.contains(wid)
                let state = s.minimized ? "最小化" : (app.isHidden ? "已隐藏"
                          : (onCurrentSpace ? "可见" : "其他空间"))

                let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, wid, [.boundsIgnoreFraming])
                    ?? CGWindowListCreateImage(.null, .optionIncludingWindow, wid, [])
                let cgs = cgsCaptureWindow(wid)
                if describe(cg).contains("✅") { cgOK += 1 }
                if describe(cgs).contains("✅") { cgsOK += 1 }

                out("\(state.padded(11))\(String(wid).padded(9))"
                    + "\(describe(cg).padded(27))\(describe(cgs).padded(27))"
                    + "\(app.localizedName ?? "?") — \(s.title.isEmpty ? "（无标题）" : s.title)")
            }
        }
        out("")
        out("窗口总数: \(total)   CGWindowList 抓到内容: \(cgOK)   CGSHWCapture 抓到内容: \(cgsOK)")
        Log.ensureDirectory()
        try? capTestBuffer.write(toFile: capTestLogPath, atomically: true, encoding: .utf8)
    }

    private static func describe(_ image: CGImage?) -> String {
        guard let image else { return "nil" }
        guard image.width > 1, image.height > 1 else { return "\(image.width)×\(image.height) 过小" }
        return "\(image.width)×\(image.height) \(image.isBlank ? "❌空白" : "✅有内容")"
    }

    // MARK: - --identtest（校验 AXUIElement 的身份语义）

    /// 整个窗口模型的身份基础是「同一个窗口在多次枚举中拿到的 AXUIElement 相等且哈希一致」。
    /// 若不成立，字典查找会失配，同一个窗口会被当成两个，表现为
    /// **两张缩略图一样、标题却不同的卡片**。这里直接验证该假设。
    static func identityTest() {
        guard requireAccessibility() else { return }
        AXWorker.shared.start()

        var problems = 0
        for app in regularApps() {
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            axApp.setMessagingTimeout(0.25)

            let first = axApp.axWindows() ?? []
            let second = axApp.axWindows() ?? []
            guard !first.isEmpty else { continue }

            var line = "\(app.localizedName ?? "?") [pid \(pid)]  \(first.count) vs \(second.count) 个窗口"

            // 同一次枚举内是否有重复元素
            if Set(first).count != first.count {
                line += "  ⚠️ 单次枚举内有重复元素"
                problems += 1
            }
            // 两次枚举之间：相等性与哈希是否一致
            for a in first {
                guard let b = second.first(where: { $0.cgWindowID != nil && $0.cgWindowID == a.cgWindowID })
                else { continue }
                if a != b {
                    line += "  ❌ 同一窗口两次枚举不相等 (wid=\(a.cgWindowID.map(String.init) ?? "—"))"
                    problems += 1
                } else if a.hashValue != b.hashValue {
                    line += "  ❌ 相等但哈希不同 (wid=\(a.cgWindowID.map(String.init) ?? "—"))"
                    problems += 1
                }
            }
            // kAXFocusedWindow 返回的元素能否在 kAXWindows 里找到
            // —— MRU 的更新完全依赖这个匹配，匹配不上就永远不会重排
            if let focused = axApp.elementAttribute(kAXFocusedWindowAttribute) {
                if first.contains(focused) {
                    line += "  focused✓"
                } else {
                    line += "  ❌ focused 元素不在窗口列表里 (wid=\(focused.cgWindowID.map(String.init) ?? "—"))"
                    problems += 1
                }
            } else {
                line += "  ⚠️ 读不到 kAXFocusedWindow"
            }
            // 不同 AX 元素是否共用同一个 CGWindowID
            let ids = first.compactMap(\.cgWindowID)
            if Set(ids).count != ids.count {
                line += "  ❌ 多个 AX 窗口共用同一个 CGWindowID"
                problems += 1
            }
            // 远程 token 暴力枚举拿到的元素是否与列表元素相等。
            // 不相等不算错（实测 WeChat 就不相等），AppRecord.merge 优先按 CGWindowID 去重；
            // 没有 wid 时只会走极保守的结构签名兜底，所以 wid 对不上意味着补发现能力会明显降级。
            if let brute = AXUIElement.windowsByBruteForce(pid: pid) {
                let byID = Dictionary(brute.compactMap { e in e.cgWindowID.map { ($0, e) } },
                                      uniquingKeysWith: { a, _ in a })
                for a in first {
                    guard let wid = a.cgWindowID else { continue }
                    if let b = byID[wid] {
                        if a != b { line += "  ⚠️ token 元素≠列表元素 (wid=\(wid))，靠 wid 去重" }
                    } else {
                        line += "  ❌ 暴力枚举找不到 wid=\(wid)"
                        problems += 1
                    }
                }
                line += "  暴力枚举\(brute.count)窗"
            } else {
                line += "  ⚠️ 暴力枚举超时"
            }
            print(line)
        }
        print("")
        print(problems == 0 ? "✅ AXUIElement 身份语义正常，可安全用作字典键"
                            : "❌ 发现 \(problems) 处身份问题")
    }

    // MARK: - --mrutest（MRU 不变量回归测试）

    /// 用手工构造的快照喂**真实的** `WindowStore` 对账逻辑，不做任何 AX 调用，
    /// 无需辅助功能权限。假窗口的 wid 取 99 万段，不会命中 SpaceProbe 的真实 level 表。
    ///
    /// 覆盖的全是踩过坑的不变量：nil ≠ 空数组、缺席容忍轮数、
    /// 误删后重新出现要恢复原 MRU 位次（墓碑）而不是追加到末尾。
    /// 改 `WindowStore` / 对账逻辑后必须跑这个。
    static func mruTest() {
        var failed = 0
        func expect(_ cond: Bool, _ what: String) {
            print("\(cond ? "✓" : "❌") \(what)")
            if !cond { failed += 1 }
        }

        let store = WindowStore.shared
        let record = AppRecord(runningApp: .current)

        func snapshot(_ n: Int, _ title: String, hasWindowID: Bool = true) -> AXWindowSnapshot {
            AXWindowSnapshot(element: AXUIElementCreateApplication(pid_t(99_900 + n)),
                             title: title,
                             role: kAXWindowRole,
                             subrole: kAXStandardWindowSubrole,
                             minimized: false,
                             fullscreen: false,
                             frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                             windowID: hasWindowID ? CGWindowID(990_000 + n) : nil,
                             hasMinimizeButton: true,
                             hasCloseButton: true)
        }
        let a = snapshot(1, "A"), b = snapshot(2, "B"), c = snapshot(3, "C")
        func titles() -> [String] { store.mru.map(\.title) }

        // `gone`：CGWindowList 也看不到任何窗口（真正的缺席）；下面显式传入，不让测试碰真实的 CG 世界
        let gone: Set<CGWindowID> = []

        // 建立初始 MRU：[A, B, C]（A = 最近使用，对应「前台是 Orca」的场景）
        store.applySnapshots([a, b, c], to: record, liveWindowIDs: gone)
        for s in [c, b, a] { record.window(for: s.element).map { store.touch($0) } }
        expect(titles() == ["A", "B", "C"], "初始顺序 [A,B,C]，实际 \(titles())")

        // 不变量 2：nil = 读取失败，一个都不能删
        store.applySnapshots(nil, to: record, liveWindowIDs: gone)
        expect(titles() == ["A", "B", "C"], "nil 快照不删除任何窗口")

        // 缺席容忍：连续 2 轮「读取成功但没出现」仍保留（Electron 瞬时空列表就是这个通道）
        store.applySnapshots([b, c], to: record, liveWindowIDs: gone)
        expect(titles() == ["A", "B", "C"], "缺席 1 轮后 A 仍在原位，实际 \(titles())")
        store.applySnapshots([b, c], to: record, liveWindowIDs: gone)
        expect(titles() == ["A", "B", "C"], "缺席 2 轮后 A 仍在原位，实际 \(titles())")

        // 回归一轮 → reducer 的缺席计数清零，重新计数
        store.applySnapshots([a, b, c], to: record, liveWindowIDs: gone)
        expect(titles() == ["A", "B", "C"], "回归后顺序不变，实际 \(titles())")
        store.applySnapshots([b, c], to: record, liveWindowIDs: gone)
        expect(titles() == ["A", "B", "C"], "计数已清零：再缺席 1 轮仍不删")

        // 连续 3 轮缺席：删除（对账清理陈旧条目的存在意义），但必须立墓碑
        store.applySnapshots([b, c], to: record, liveWindowIDs: gone)
        store.applySnapshots([b, c], to: record, liveWindowIDs: gone)
        expect(titles() == ["B", "C"], "连续 3 轮缺席后 A 被移除，实际 \(titles())")

        // 核心回归（Orca 排到末尾的 bug）：重新出现时恢复原位次，而不是追加到末尾
        store.applySnapshots([a, b, c], to: record, liveWindowIDs: gone)
        expect(titles() == ["A", "B", "C"], "A 重新出现后恢复原位次 0，实际 \(titles())")

        // 真正的新窗口没有墓碑，仍追加到末尾
        let d = snapshot(4, "D")
        store.applySnapshots([a, b, c, d], to: record, liveWindowIDs: gone)
        expect(titles() == ["A", "B", "C", "D"], "全新窗口 D 追加到末尾，实际 \(titles())")

        // 其他 Space：AX 列表里没有 A，但 CGWindowList 仍看得到它 → 无论多少轮都不算缺席
        //（全屏视频窗口「时隐时现」的根因：kAXWindows 不返回其他 Space 上的窗口）
        let aOnOtherSpace: Set<CGWindowID> = [a.windowID!]
        for _ in 0..<5 { store.applySnapshots([b, c, d], to: record, liveWindowIDs: aOnOtherSpace) }
        expect(titles() == ["A", "B", "C", "D"], "A 在其他 Space（CG 可见）缺席 5 轮仍保留，实际 \(titles())")

        // 同一 CGWindowID 以不相等的 AX 元素出现（WeChat 实测）：视作同一窗口，不建第二条
        var twin = snapshot(9, "A′")
        twin = AXWindowSnapshot(element: twin.element, title: "A′", role: twin.role, subrole: twin.subrole,
                                minimized: false, fullscreen: false, frame: twin.frame,
                                windowID: a.windowID, hasMinimizeButton: true, hasCloseButton: true)
        store.applySnapshots([twin, b, c, d], to: record, liveWindowIDs: gone)
        expect(titles() == ["A′", "B", "C", "D"], "同 wid 的孪生元素合并进 A（标题随之更新）而非新增，实际 \(titles())")
        expect(store.mru.filter { $0.cgWindowID == a.windowID }.count == 1, "同 wid 只有一条记录")

        // A 切到 B 后暂时从模型消失，在下一次面板可见期间被重新发现。
        record.window(for: b.element).map { store.touch($0) }
        for _ in 0..<3 { store.applySnapshots([b, c, d], to: record) }
        expect(titles() == ["B", "C", "D"], "A 缺席期间 MRU 只保留其他窗口")
        store.beginSwitcherPresentation()
        store.applySnapshots([twin, b, c, d], to: record)
        record.window(for: d.element).map { store.touch($0) }
        store.endSwitcherPresentation()
        expect(titles() == ["B", "A′", "C", "D"], "面板打开期间重新发现的 A 恢复到第二位，实际 \(titles())")

        // 两个同标题、同尺寸位置的 AX 窗口暂时取不到 CGWindowID。
        let first = snapshot(10, "Untitled", hasWindowID: false)
        let second = snapshot(11, "Untitled", hasWindowID: false)
        let numbered = [b, twin, c, d]
        let expectedCount = numbered.count + 2
        store.applySnapshots(numbered + [first, second], to: record)
        expect(store.mru.count == expectedCount, "同一轮首次发现两个无 wid 窗口时两者都保留，实际 \(store.mru.count - numbered.count)")

        let known = snapshot(12, "另一个标题", hasWindowID: false)
        let newcomer = snapshot(13, "另一个标题", hasWindowID: false)
        store.applySnapshots(numbered + [first, second, known], to: record)
        let withBoth = numbered + [first, second, newcomer, known]
        store.applySnapshots(withBoth, to: record)
        expect(record.window(for: newcomer.element) != nil
               && record.window(for: newcomer.element) !== record.window(for: known.element),
               "新窗口排在同轮仍可见的旧窗口前面时也不合并")

        let oldElement = snapshot(14, "AX 元素重建", hasWindowID: false)
        let replacement = snapshot(15, "AX 元素重建", hasWindowID: false)
        store.applySnapshots(withBoth + [oldElement], to: record)
        let oldWindow = record.window(for: oldElement.element)
        store.applySnapshots(withBoth + [replacement], to: record)
        expect(oldWindow != nil && record.window(for: replacement.element) === oldWindow,
               "只有一个旧窗口缺席且只有一个匹配快照时仍可恢复 AX 别名")

        let ambiguous = snapshot(16, "AX 元素重建", hasWindowID: false)
        let otherAmbiguous = snapshot(17, "AX 元素重建", hasWindowID: false)
        store.applySnapshots(withBoth + [ambiguous, otherAmbiguous], to: record)
        expect(record.window(for: ambiguous.element) != nil && record.window(for: otherAmbiguous.element) != nil
               && record.window(for: ambiguous.element) !== oldWindow
               && record.window(for: otherAmbiguous.element) !== oldWindow
               && record.window(for: ambiguous.element) !== record.window(for: otherAmbiguous.element),
               "两个新元素都像同一个旧窗口时，分别保留等待下一轮对账")

        let incrementalRecord = AppRecord(runningApp: .current)
        _ = incrementalRecord.merge([first], isFullEnumeration: true)
        _ = incrementalRecord.merge([second], isFullEnumeration: false)
        expect(incrementalRecord.allWindows().count == 2, "单个 AX 事件没有全量观测，不合并两个无 wid 的窗口")

        // 切换器面板延迟显出状态机：快速盲切零闪烁，按住超时或继续按 Tab / 导航键立即显出。
        var quickSwitch = SwitcherController.Presentation()
        expect(quickSwitch.begin(windowCount: 4, forward: true, delayed: true) == .scheduleReveal,
               "首次 Option+Tab 进入待显期而非立即建窗")
        expect(quickSwitch.isActive && !quickSwitch.isPanelVisible && quickSwitch.selectedIndex == 1,
               "待显期内会话已激活并默认指向第 2 个窗口，但面板未上屏")
        expect(quickSwitch.confirm() == .confirm(index: 1) && !quickSwitch.isActive,
               "待显期内快速松开直接确认第 2 个窗口，全程不上屏")
        expect(quickSwitch.confirm() == .none, "tap 与 watchdog 双重触发松开时只确认一次")

        var holdReveal = SwitcherController.Presentation()
        _ = holdReveal.begin(windowCount: 3, forward: true, delayed: true)
        expect(holdReveal.revealTimerFired() == .revealNow && holdReveal.isPanelVisible && holdReveal.selectedIndex == 1,
               "按住超过阈值后显出面板，保持选中第 2 个窗口")
        expect(holdReveal.step(1) == .updateSelection && holdReveal.selectedIndex == 2,
               "已上屏后再按 Tab 仅更新高亮，不重复建窗")

        var secondTabReveal = SwitcherController.Presentation()
        _ = secondTabReveal.begin(windowCount: 4, forward: true, delayed: true)
        expect(secondTabReveal.step(1) == .revealNow && secondTabReveal.isPanelVisible && secondTabReveal.selectedIndex == 2,
               "待显期内按第 2 下 Tab 立即弹出面板并推进到第 3 个窗口")
        expect(secondTabReveal.revealTimerFired() == .none, "提前弹窗后原延迟定时器不再重复触发")

        var pendingEsc = SwitcherController.Presentation()
        _ = pendingEsc.begin(windowCount: 3, forward: false, delayed: true)
        expect(pendingEsc.selectedIndex == 2 && pendingEsc.cancel() == .cancel && !pendingEsc.isActive,
               "待显期内按 Esc 静默取消，不闪现面板")

        var immediateMenu = SwitcherController.Presentation()
        expect(immediateMenu.begin(windowCount: 3, forward: true, delayed: false) == .revealNow && immediateMenu.isPanelVisible,
               "菜单呼出或 Carbon 降级模式直接立即上屏")

        // MS Edge 最近 3 个标签页混排与去重不变量回归测试
        final class DummyToken {}
        let edgeToken1 = DummyToken(), edgeToken2 = DummyToken(), termToken = DummyToken()
        let edgeKey1 = ObjectIdentifier(edgeToken1)
        let edgeKey2 = ObjectIdentifier(edgeToken2)
        let termKey = ObjectIdentifier(termToken)

        var tickSeed: UInt64 = 10
        func nextTick() -> UInt64 { tickSeed += 1; return tickSeed }

        func makeEdgeWin(_ id: String = "w1", frame: CGRect = CGRect(x: 0, y: 0, width: 1200, height: 800),
                         active: Int, tabs: [(String, String)]) -> EdgeTabTracker.BrowserWindowSnapshot {
            let list = tabs.enumerated().map { idx, pair in
                EdgeTabTracker.TabSnapshot(id: pair.0, index: idx + 1, title: pair.1)
            }
            let activeTitle = (active >= 1 && active <= list.count) ? list[active - 1].title : ""
            return EdgeTabTracker.BrowserWindowSnapshot(id: id, title: activeTitle, frame: frame,
                                                        activeTabIndex: active, tabs: list)
        }

        func labels(_ entries: [EdgeTabTracker.MergedEntry]) -> [String] {
            entries.map { entry in
                switch entry {
                case .hostWindow(let k): return k == termKey ? "Terminal" : "EdgeWindow"
                case .edgeTab(_, let t): return "\(t.tabID)\(t.isActiveInWindow ? "*" : "")"
                }
            }
        }

        var edgeTracker = EdgeTabTracker()
        let fiveTabs = [("t1", "文档"), ("t2", "搜索"), ("t3", "仓库"), ("t4", "邮件"), ("t5", "日志")]

        // 1. 无快照时退回普通窗口模式
        let fallbackEntries = edgeTracker.merge(hosts: [
            .init(key: edgeKey1, cgWindowID: 101, isEdge: true, title: "文档 - Edge",
                  frame: CGRect(x: 0, y: 0, width: 1200, height: 800), lastUsedTick: 10, mruOrder: 0),
            .init(key: termKey, cgWindowID: 202, isEdge: false, title: "zsh",
                  frame: CGRect(x: 50, y: 50, width: 900, height: 600), lastUsedTick: 9, mruOrder: 1),
        ])
        expect(labels(fallbackEntries) == ["EdgeWindow", "Terminal"], "未拿到 Edge 快照时无缝退回单窗口模式")

        // 2. 依次访问 t3 -> t2 -> Terminal -> t1：最多出现 3 个最近 Edge 标签，且 Terminal 保持在第 2 位
        _ = edgeTracker.applySnapshot([makeEdgeWin(active: 3, tabs: fiveTabs)], edgeIsFrontmost: true, allocateTick: nextTick) // t3 = 11
        _ = edgeTracker.applySnapshot([makeEdgeWin(active: 2, tabs: fiveTabs)], edgeIsFrontmost: true, allocateTick: nextTick) // t2 = 12
        let termTick = nextTick() // Terminal = 13
        _ = edgeTracker.applySnapshot([makeEdgeWin(active: 1, tabs: fiveTabs)], edgeIsFrontmost: true, allocateTick: nextTick) // t1 = 14
        let edgeWinTick = nextTick() // Edge window = 15

        let interleaved = edgeTracker.merge(hosts: [
            .init(key: edgeKey1, cgWindowID: 101, isEdge: true, title: "文档 - Microsoft Edge",
                  frame: CGRect(x: 0, y: 0, width: 1200, height: 800), lastUsedTick: edgeWinTick, mruOrder: 0),
            .init(key: termKey, cgWindowID: 202, isEdge: false, title: "zsh",
                  frame: CGRect(x: 50, y: 50, width: 900, height: 600), lastUsedTick: termTick, mruOrder: 1),
        ])
        expect(labels(interleaved) == ["t1*", "Terminal", "t2", "t3"],
               "跨应用与最近 3 个 Edge 标签按真实访问顺序混排且不重复占坑，实际 \(labels(interleaved))")

        // 3. 在 Edge 内连续切标签 t3 -> t2 -> t1：3 个标签排在最前，快速 Option+Tab 直接在标签间切换
        _ = edgeTracker.applySnapshot([makeEdgeWin(active: 3, tabs: fiveTabs)], edgeIsFrontmost: true, allocateTick: nextTick)
        _ = edgeTracker.applySnapshot([makeEdgeWin(active: 2, tabs: fiveTabs)], edgeIsFrontmost: true, allocateTick: nextTick)
        _ = edgeTracker.applySnapshot([makeEdgeWin(active: 1, tabs: fiveTabs)], edgeIsFrontmost: true, allocateTick: nextTick)
        let edgeLatestTick = nextTick()
        let inEdgeOrder = edgeTracker.merge(hosts: [
            .init(key: edgeKey1, cgWindowID: 101, isEdge: true, title: "文档 - Microsoft Edge",
                  frame: CGRect(x: 0, y: 0, width: 1200, height: 800), lastUsedTick: edgeLatestTick, mruOrder: 0),
            .init(key: termKey, cgWindowID: 202, isEdge: false, title: "zsh",
                  frame: CGRect(x: 50, y: 50, width: 900, height: 600), lastUsedTick: termTick, mruOrder: 1),
        ])
        expect(labels(inEdgeOrder) == ["t1*", "t2", "t3", "Terminal"],
               "Edge 内连续切换 3 个标签后按最近顺序排列并封顶 3 个，实际 \(labels(inEdgeOrder))")

        // 4. 切换器确认选中后台标签 t2 时立即乐观更新位次，且后续同标签回声快照不打乱顺序
        let targetT2 = EdgeTabTracker.TabTarget(aeWindowID: "w1", tabID: "t2", tabIndex: 2,
                                                title: "搜索", isActiveInWindow: false)
        edgeTracker.noteTabSelected(targetT2, tick: nextTick())
        let afterFocusTick = nextTick()
        _ = edgeTracker.applySnapshot([makeEdgeWin(active: 2, tabs: fiveTabs)], edgeIsFrontmost: true, allocateTick: nextTick)
        let afterSelect = edgeTracker.merge(hosts: [
            .init(key: edgeKey1, cgWindowID: 101, isEdge: true, title: "搜索 - Microsoft Edge",
                  frame: CGRect(x: 0, y: 0, width: 1200, height: 800), lastUsedTick: afterFocusTick, mruOrder: 0),
            .init(key: termKey, cgWindowID: 202, isEdge: false, title: "zsh",
                  frame: CGRect(x: 50, y: 50, width: 900, height: 600), lastUsedTick: termTick, mruOrder: 1),
        ])
        expect(labels(afterSelect) == ["t2*", "t1", "t3", "Terminal"],
               "通过切换器切到后台标签后立即与原激活标签互换前两位，实际 \(labels(afterSelect))")

        // 5. 关闭标签 t1 后立即从切换列表剔除
        let afterCloseTabs = [("t2", "搜索"), ("t3", "仓库"), ("t4", "邮件"), ("t5", "日志")]
        _ = edgeTracker.applySnapshot([makeEdgeWin(active: 1, tabs: afterCloseTabs)], edgeIsFrontmost: true, allocateTick: nextTick)
        let afterClose = edgeTracker.merge(hosts: [
            .init(key: edgeKey1, cgWindowID: 101, isEdge: true, title: "搜索 - Microsoft Edge",
                  frame: CGRect(x: 0, y: 0, width: 1200, height: 800), lastUsedTick: afterFocusTick, mruOrder: 0),
            .init(key: termKey, cgWindowID: 202, isEdge: false, title: "zsh",
                  frame: CGRect(x: 50, y: 50, width: 900, height: 600), lastUsedTick: termTick, mruOrder: 1),
        ])
        expect(!labels(afterClose).contains("t1") && labels(afterClose).count == 4,
               "已关闭标签从历史与候选列表中清理，实际 \(labels(afterClose))")

        // 6. 多 Edge 窗口配对：两个独立 Edge 窗口各自保留激活标签，总 Edge 卡片仍封顶 3 张
        let frame1 = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let frame2 = CGRect(x: 400, y: 120, width: 1000, height: 700)
        _ = edgeTracker.applySnapshot([
            makeEdgeWin("w1", frame: frame1, active: 1, tabs: afterCloseTabs),
            makeEdgeWin("w2", frame: frame2, active: 1, tabs: [("w2t1", "副窗首页"), ("w2t2", "副窗次页")])
        ], edgeIsFrontmost: true, allocateTick: nextTick)
        let multiWin = edgeTracker.merge(hosts: [
            .init(key: edgeKey1, cgWindowID: 101, isEdge: true, title: "搜索 - Microsoft Edge",
                  frame: frame1, lastUsedTick: nextTick(), mruOrder: 0),
            .init(key: edgeKey2, cgWindowID: 102, isEdge: true, title: "副窗首页 - Microsoft Edge",
                  frame: frame2, lastUsedTick: termTick - 1, mruOrder: 2),
            .init(key: termKey, cgWindowID: 202, isEdge: false, title: "zsh",
                  frame: CGRect(x: 50, y: 50, width: 900, height: 600), lastUsedTick: termTick, mruOrder: 1),
        ])
        let edgeCardsInMulti = multiWin.filter { if case .edgeTab = $0 { return true } else { return false } }
        expect(edgeCardsInMulti.count == 3 && labels(multiWin).contains("w2t1*"),
               "多个 Edge 窗口按几何与标题配对，保留各窗激活标签且总数封顶 3，实际 \(labels(multiWin))")

        print("")
        print(failed == 0 ? "✅ MRU 不变量全部通过" : "❌ \(failed) 项断言失败")
        if failed > 0 { exit(1) }
    }

    // MARK: - 共用

    private static func requireAccessibility() -> Bool {
        guard Permissions.accessibilityGranted else {
            print("""
            ✗ 未获得「辅助功能」权限，无法枚举窗口。

            请在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 SwiftAltTab，
            然后重新运行本命令。
            """)
            return false
        }
        return true
    }

    private static func regularApps() -> [NSRunningApplication] {
        let myPID = getpid()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != myPID }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    /// 并发枚举所有 app。诊断模式给足 3 秒预算（正常运行时是 0.35 秒）。
    /// 走与运行时相同的 `AppRecord.enumerateBlocking`，所以其他 Space 上的窗口也会被补发现。
    private static func observeAll(_ apps: [NSRunningApplication]) -> [pid_t: [AXWindowSnapshot]] {
        let live = SpaceProbe.liveWindowIDsForDiagnostics()
        let tasks = apps.map { app -> (key: pid_t, work: () -> [AXWindowSnapshot]) in
            let pid = app.processIdentifier
            let record = AppRecord(runningApp: app)
            return (key: pid, work: { record.enumerateBlocking(candidates: live[pid] ?? []) ?? [] })
        }
        return AXWorker.runConcurrentlyBlocking(tasks, budget: 3.0)
    }
}

private extension String {
    /// 按显示宽度右侧补空格（CJK 字符按 2 列计），让诊断输出能对齐
    func padded(_ width: Int) -> String {
        let displayWidth = reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
        return self + String(repeating: " ", count: max(0, width - displayWidth))
    }
}
