import AppKit

// 纯逻辑回归测试不需要启动图形会话。
if CommandLine.arguments.contains("--docktest") {
    Diagnostics.dockTest()
    exit(0)
}
if CommandLine.arguments.contains("--mrutest") {
    Diagnostics.mruTest()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate

// 调试模式：打印窗口列表 / AX 诊断后退出
if CommandLine.arguments.contains("--diagnose") {
    Diagnostics.diagnose()
    exit(0)
}
if CommandLine.arguments.contains("--reconcile") {
    DistributedNotificationCenter.default().postNotificationName(
        AppDelegate.reconcileNotification, object: nil, userInfo: nil, deliverImmediately: true)
    print("已触发全量对账")
    exit(0)
}
if CommandLine.arguments.contains("--dump-mru") {
    let responsePath = AppDelegate.dumpPath
    try? FileManager.default.removeItem(atPath: responsePath)
    DistributedNotificationCenter.default().postNotificationName(
        AppDelegate.dumpNotification,
        object: nil,
        userInfo: ["responsePath": responsePath],
        deliverImmediately: true)
    Thread.sleep(forTimeInterval: 0.6)
    print((try? String(contentsOfFile: responsePath, encoding: .utf8))
          ?? "未收到响应 —— SwiftAltTab 没在运行？")
    exit(0)
}
if CommandLine.arguments.contains("--identtest") {
    Diagnostics.identityTest()
    exit(0)
}
if CommandLine.arguments.contains("--captest") {
    Diagnostics.capTest()
    exit(0)
}
if CommandLine.arguments.contains("--list") {
    Diagnostics.list()
    exit(0)
}

app.setActivationPolicy(.accessory) // LSUIElement：无 Dock 图标
app.run()
