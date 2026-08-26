import AppKit

/// 权限引导窗口。
///
/// LSUIElement 后台应用直接弹系统授权对话框时用户看不到任何上下文，
/// 所以先展示这个窗口解释「为什么需要」，再由用户点击按钮触发系统对话框。
/// 窗口打开期间每秒刷新一次状态指示灯，用户在系统设置里勾选后这里会实时变绿。
final class OnboardingWindowController: NSWindowController {

    static let shared = OnboardingWindowController()

    private var pollTimer: Timer?
    private var rows: [PermissionRow] = []

    // MARK: - 构建

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "SwiftAltTab 权限设置"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.contentView = buildContent()
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    private func buildContent() -> NSView {
        let title = NSTextField(labelWithString: "SwiftAltTab 需要以下权限")
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        let accessibility = PermissionRow(
            name: "辅助功能",
            requirement: "必需",
            detail: "用于枚举真实窗口、精确切换到指定窗口、恢复最小化窗口，\n以及全局捕获 Option+Tab 并识别「松开 Option 确认」。",
            isGranted: { Permissions.accessibilityGranted },
            onGrant: {
                Permissions.requestAccessibility()
                Permissions.openAccessibilitySettings()
            })

        let screen = PermissionRow(
            name: "屏幕录制",
            requirement: "可选",
            detail: "用于生成窗口预览缩略图。未授权时用应用图标代替，\n其余功能不受影响。授权后需重启 App 才会生效。",
            isGranted: { Permissions.screenRecordingGranted },
            onGrant: {
                Permissions.requestScreenRecording()
                Permissions.openScreenRecordingSettings()
            })

        rows = [accessibility, screen]

        let hint = NSTextField(labelWithString: "在系统设置里勾选后，这里会自动变为已授权，无需重启。")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [title, accessibility, screen, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),
        ])
        return container
    }

    // MARK: - 显示 / 轮询

    /// 展示引导窗。后台应用必须临时切到 .regular 才能把窗口带到前台并获得焦点。
    func show() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        refresh()
        startPolling()
    }

    private func startPolling() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func refresh() {
        rows.forEach { $0.refresh() }
    }
}

extension OnboardingWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        stopPolling()
        // 关窗后恢复无 Dock 图标的后台形态
        NSApp.setActivationPolicy(.accessory)
    }
}

// MARK: - 单条权限行

/// 一行权限：状态灯 + 名称 + 必需/可选标签 + 说明 + 授权按钮
private final class PermissionRow: NSView {

    private let dot = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let button = NSButton(title: "去授权", target: nil, action: nil)
    private let isGranted: () -> Bool
    private let onGrant: () -> Void

    init(name: String, requirement: String, detail: String,
         isGranted: @escaping () -> Bool, onGrant: @escaping () -> Void) {
        self.isGranted = isGranted
        self.onGrant = onGrant
        super.init(frame: .zero)

        dot.imageScaling = .scaleProportionallyUpOrDown
        dot.translatesAutoresizingMaskIntoConstraints = false

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)

        let tag = NSTextField(labelWithString: requirement)
        tag.font = .systemFont(ofSize: 11)
        tag.textColor = requirement == "必需" ? .systemRed : .secondaryLabelColor

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor

        button.bezelStyle = .rounded
        button.controlSize = .small
        button.target = self
        button.action = #selector(grantTapped)

        let header = NSStackView(views: [dot, nameLabel, tag, statusLabel, button])
        header.orientation = .horizontal
        header.spacing = 6
        header.alignment = .centerY
        header.setHuggingPriority(.defaultLow, for: .horizontal)

        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [header, detailLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 12),
            dot.heightAnchor.constraint(equalToConstant: 12),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    @objc private func grantTapped() { onGrant() }

    func refresh() {
        let granted = isGranted()
        let symbol = granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
        dot.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        dot.contentTintColor = granted ? .systemGreen : .systemOrange
        statusLabel.stringValue = granted ? "已授权" : "未授权"
        button.isHidden = granted
    }
}
