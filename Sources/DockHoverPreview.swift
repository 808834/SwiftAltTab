import AppKit
import ApplicationServices
import QuartzCore

// MARK: - Dock 方向与并列排版纯逻辑（可直接做无 UI 确定性回归测试）

enum DockEdge: Equatable {
    case bottom
    case left
    case right
}

/// Dock 悬停预览的纯几何与排版计算器。
enum DockPreviewLayout {
    static let panelPadding: CGFloat = 5
    static let cardSpacing: CGFloat = 6
    static let cardHPadding: CGFloat = 4
    static let cardVPadding: CGFloat = 4
    static let titleHeight: CGFloat = 19
    static let titleGap: CGFloat = 4
    static let defaultThumbHeight: CGFloat = 136
    static let minThumbHeight: CGFloat = 82
    static let baseMinThumbWidth: CGFloat = 108
    static let baseMaxThumbWidth: CGFloat = 256
    static let screenMargin: CGFloat = 12
    static let bottomGap: CGFloat = 12
    static let sideGap: CGFloat = 8

    struct RowMetrics: Equatable {
        let cardSizes: [CGSize]
        let thumbHeight: CGFloat
        let contentWidth: CGFloat
        let viewportWidth: CGFloat
        let cardHeight: CGFloat
        let needsHorizontalScroll: Bool
    }

    /// 根据图标在屏幕中的 AppKit 坐标判断 Dock 贴靠在哪条边。
    static func detectEdge(iconRect: CGRect, screenFrame: CGRect) -> DockEdge {
        let distBottom = max(0, iconRect.midY - screenFrame.minY)
        let distLeft = max(0, iconRect.midX - screenFrame.minX)
        let distRight = max(0, screenFrame.maxX - iconRect.midX)
        if distLeft < distBottom, distLeft <= distRight, distLeft <= 180 {
            return .left
        }
        if distRight < distBottom, distRight < distLeft, distRight <= 180 {
            return .right
        }
        return .bottom
    }

    /// 计算单个或多个窗口水平并列排布时的卡片尺寸；窗口较多时按比例平滑缩小，确保尽量单行完整并列。
    static func computeRow(aspects: [CGFloat], maxContentWidth: CGFloat) -> RowMetrics {
        let safeMaxWidth = max(maxContentWidth, baseMinThumbWidth + cardHPadding * 2)
        guard !aspects.isEmpty else {
            return RowMetrics(cardSizes: [], thumbHeight: defaultThumbHeight,
                              contentWidth: 0, viewportWidth: 0, cardHeight: 0,
                              needsHorizontalScroll: false)
        }

        func measure(thumbHeight: CGFloat) -> (sizes: [CGSize], totalWidth: CGFloat, cardHeight: CGFloat) {
            let h = round(thumbHeight)
            let scale = thumbHeight / defaultThumbHeight
            let minW = round(baseMinThumbWidth * scale)
            let maxW = round(baseMaxThumbWidth * scale)
            let cardH = h + cardVPadding * 2 + titleHeight + titleGap
            let sizes = aspects.map { rawAspect -> CGSize in
                let aspect = (rawAspect.isFinite && rawAspect > 0.1) ? rawAspect : 1.6
                let thumbW = round(min(max(thumbHeight * aspect, minW), maxW))
                return CGSize(width: thumbW + cardHPadding * 2, height: cardH)
            }
            let totalW = sizes.reduce(CGFloat(0)) { $0 + $1.width }
                + CGFloat(max(sizes.count - 1, 0)) * cardSpacing
            return (sizes, totalW, cardH)
        }

        let full = measure(thumbHeight: defaultThumbHeight)
        if aspects.count == 1 || full.totalWidth <= safeMaxWidth {
            return RowMetrics(cardSizes: full.sizes,
                              thumbHeight: round(defaultThumbHeight),
                              contentWidth: full.totalWidth,
                              viewportWidth: min(full.totalWidth, safeMaxWidth),
                              cardHeight: full.cardHeight,
                              needsHorizontalScroll: full.totalWidth > safeMaxWidth)
        }

        let smallest = measure(thumbHeight: minThumbHeight)
        if smallest.totalWidth > safeMaxWidth {
            return RowMetrics(cardSizes: smallest.sizes,
                              thumbHeight: round(minThumbHeight),
                              contentWidth: smallest.totalWidth,
                              viewportWidth: safeMaxWidth,
                              cardHeight: smallest.cardHeight,
                              needsHorizontalScroll: true)
        }

        // 在 [minThumbHeight, defaultThumbHeight] 内二分求解能单行并列放下的最大预览高度
        var low = minThumbHeight
        var high = defaultThumbHeight
        for _ in 0..<16 {
            let mid = (low + high) / 2
            if measure(thumbHeight: mid).totalWidth <= safeMaxWidth {
                low = mid
            } else {
                high = mid
            }
        }
        let fitted = measure(thumbHeight: floor(low))
        return RowMetrics(cardSizes: fitted.sizes,
                          thumbHeight: floor(low),
                          contentWidth: fitted.totalWidth,
                          viewportWidth: fitted.totalWidth,
                          cardHeight: fitted.cardHeight,
                          needsHorizontalScroll: false)
    }

    /// 计算某屏幕上允许用于卡片并列的最大内容宽度。
    static func maxContentWidth(screenFrame: CGRect, iconRect: CGRect, edge: DockEdge) -> CGFloat {
        let outerReserve = screenMargin * 2 + panelPadding * 2
        switch edge {
        case .bottom:
            return max(240, screenFrame.width - outerReserve)
        case .left:
            let available = screenFrame.maxX - (iconRect.maxX + sideGap) - screenMargin - panelPadding * 2
            return max(240, available)
        case .right:
            let available = (iconRect.minX - sideGap) - screenFrame.minX - screenMargin - panelPadding * 2
            return max(240, available)
        }
    }

    /// 将预览面板对齐到 Dock 图标正上方（或左右侧），并严格夹紧在屏幕可视边界内。
    static func panelFrame(panelSize: CGSize,
                           iconRect: CGRect,
                           screenFrame: CGRect,
                           visibleFrame: CGRect,
                           edge: DockEdge) -> CGRect {
        let minX = screenFrame.minX + screenMargin
        let maxX = max(minX, screenFrame.maxX - screenMargin - panelSize.width)
        let minY = screenFrame.minY + screenMargin
        let topLimit = min(visibleFrame.maxY, screenFrame.maxY)
        let maxY = max(minY, topLimit - screenMargin - panelSize.height)

        let x: CGFloat
        let y: CGFloat
        switch edge {
        case .bottom:
            let idealX = iconRect.midX - panelSize.width / 2
            x = min(max(idealX, minX), maxX)
            let idealY = iconRect.maxY + bottomGap
            y = min(max(idealY, minY), maxY)
        case .left:
            let idealX = iconRect.maxX + sideGap
            x = min(max(idealX, minX), maxX)
            let idealY = iconRect.midY - panelSize.height / 2
            y = min(max(idealY, minY), maxY)
        case .right:
            let idealX = iconRect.minX - sideGap - panelSize.width
            x = min(max(idealX, minX), maxX)
            let idealY = iconRect.midY - panelSize.height / 2
            y = min(max(idealY, minY), maxY)
        }
        return CGRect(x: round(x), y: round(y), width: round(panelSize.width), height: round(panelSize.height))
    }

    /// 判断鼠标是否仍处于「当前 Dock 图标 → 宽预览面板」的 V 形斜向移动走廊内。
    ///
    /// 多窗口并列时面板远宽于单个 Dock 图标；用线性插值梯形连接图标与面板迎面边，
    /// 既保证鼠标从图标斜向移往最左/最右窗口卡片时不会中途收起面板，
    /// 又不会把 Dock 上左右相邻的其他图标误划入宽走廊。
    static func isInsideCorridor(point: CGPoint,
                                 iconRect: CGRect,
                                 panelFrame: CGRect,
                                 edge: DockEdge) -> Bool {
        let panelExpanded = panelFrame.insetBy(dx: -10, dy: -10)
        if panelExpanded.contains(point) { return true }
        let iconExpanded = iconRect.insetBy(dx: -8, dy: -8)
        if iconExpanded.contains(point) { return true }

        let slack: CGFloat = 16
        switch edge {
        case .bottom:
            let y0 = iconExpanded.midY
            let y1 = panelExpanded.minY
            guard y1 > y0, point.y >= iconExpanded.minY, point.y <= panelExpanded.maxY else { return false }
            let t = min(max((point.y - y0) / (y1 - y0), 0), 1)
            let leftX = iconExpanded.minX + (panelExpanded.minX - iconExpanded.minX) * t - slack
            let rightX = iconExpanded.maxX + (panelExpanded.maxX - iconExpanded.maxX) * t + slack
            return point.x >= leftX && point.x <= rightX

        case .left:
            let x0 = iconExpanded.midX
            let x1 = panelExpanded.minX
            guard x1 > x0, point.x >= iconExpanded.minX, point.x <= panelExpanded.maxX else { return false }
            let t = min(max((point.x - x0) / (x1 - x0), 0), 1)
            let bottomY = iconExpanded.minY + (panelExpanded.minY - iconExpanded.minY) * t - slack
            let topY = iconExpanded.maxY + (panelExpanded.maxY - iconExpanded.maxY) * t + slack
            return point.y >= bottomY && point.y <= topY

        case .right:
            let x0 = iconExpanded.midX
            let x1 = panelExpanded.maxX
            guard x0 > x1, point.x <= iconExpanded.maxX, point.x >= panelExpanded.minX else { return false }
            let t = min(max((x0 - point.x) / (x0 - x1), 0), 1)
            let bottomY = iconExpanded.minY + (panelExpanded.minY - iconExpanded.minY) * t - slack
            let topY = iconExpanded.maxY + (panelExpanded.maxY - iconExpanded.maxY) * t + slack
            return point.y >= bottomY && point.y <= topY
        }
    }

    /// 首次弹出或收起时沿 Dock 法线方向的滑移偏移量（AppKit 坐标系：向上/向右为正）。
    static func flyoutOffset(for edge: DockEdge, distance: CGFloat) -> CGPoint {
        switch edge {
        case .bottom: return CGPoint(x: 0, y: -distance)
        case .left:   return CGPoint(x: -distance, y: 0)
        case .right:  return CGPoint(x: distance, y: 0)
        }
    }

    /// 计算静止透明承载画布的屏幕矩形：覆盖当前屏幕整条 Dock 预览带并留足阴影余量，
    /// 使 A → B → C 跨图标滑移全程无需调用 `NSWindow.setFrame`，彻底避开 WindowServer 窗口重分配与阴影重算卡顿。
    static func stageCanvasFrame(screenFrame: CGRect,
                                 visibleFrame: CGRect,
                                 targetBubbleFrame: CGRect,
                                 edge: DockEdge) -> CGRect {
        let shadowPad: CGFloat = 32
        switch edge {
        case .bottom:
            let minY = max(screenFrame.minY, targetBubbleFrame.minY - shadowPad)
            let height = min(screenFrame.height - (minY - screenFrame.minY),
                             max(targetBubbleFrame.maxY - minY + shadowPad, 260))
            return CGRect(x: screenFrame.minX, y: round(minY),
                          width: screenFrame.width, height: round(height))
        case .left:
            let minX = max(screenFrame.minX, targetBubbleFrame.minX - shadowPad)
            let width = min(screenFrame.maxX - minX,
                            max(targetBubbleFrame.maxX - minX + shadowPad, 420))
            return CGRect(x: round(minX), y: screenFrame.minY,
                          width: round(width), height: min(visibleFrame.maxY, screenFrame.maxY) - screenFrame.minY)
        case .right:
            let maxX = min(screenFrame.maxX, targetBubbleFrame.maxX + shadowPad)
            let width = min(maxX - screenFrame.minX,
                            max(maxX - targetBubbleFrame.minX + shadowPad, 420))
            return CGRect(x: round(maxX - width), y: screenFrame.minY,
                          width: round(width), height: min(visibleFrame.maxY, screenFrame.maxY) - screenFrame.minY)
        }
    }

    /// 从图标 A 滑向图标 B 时，新内容相对目标中心的入场位移（顺着鼠标移动方向自然滑入）。
    static func switchContentOffset(from oldFrame: CGRect,
                                    to newFrame: CGRect,
                                    edge: DockEdge,
                                    distance: CGFloat = 14) -> CGPoint {
        switch edge {
        case .bottom:
            let dx = newFrame.midX - oldFrame.midX
            if abs(dx) < 2 { return .zero }
            return CGPoint(x: dx > 0 ? distance : -distance, y: 0)
        case .left, .right:
            let dy = newFrame.midY - oldFrame.midY
            if abs(dy) < 2 { return .zero }
            return CGPoint(x: 0, y: dy > 0 ? distance : -distance)
        }
    }
}

// MARK: - Dock 图标与运行中应用匹配器（支持标准化路径、软链/Cryptex 解析与 BundleID 兜底）

struct DockIconIdentity: Equatable {
    let key: String
    let url: URL?
    let standardizedPath: String?
    let resolvedPath: String?
    let bundleIdentifier: String?
    let title: String?

    init(url: URL?, bundleIdentifier: String?, title: String?, resolvedPathOverride: String? = nil) {
        self.url = url
        let stdPath = url?.isFileURL == true ? url?.standardizedFileURL.path : nil
        self.standardizedPath = stdPath
        self.resolvedPath = resolvedPathOverride
            ?? (url?.isFileURL == true ? url?.resolvingSymlinksInPath().standardizedFileURL.path : nil)
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        if let stdPath {
            self.key = "url:\(stdPath)"
        } else if let bundleIdentifier, !bundleIdentifier.isEmpty {
            self.key = "bundle:\(bundleIdentifier)"
        } else {
            self.key = "title:\(title ?? "")"
        }
    }
}

enum DockAppMatcher {
    struct AppDescriptor: Equatable {
        let pid: pid_t
        let standardizedPath: String?
        let resolvedPath: String?
        let bundleIdentifier: String?
        let localizedName: String?
    }

    /// 优先按路径精确匹配（隔离同名不同目录的两个副本），找不到时回退软链解析路径与 BundleID（兼容 Safari Cryptex 等）。
    static func matchingPIDs(for icon: DockIconIdentity, in apps: [AppDescriptor]) -> [pid_t] {
        if let std = icon.standardizedPath {
            let exact = apps.filter { $0.standardizedPath == std }.map(\.pid)
            if !exact.isEmpty { return exact }
        }
        if let resolved = icon.resolvedPath {
            let symlinked = apps.filter { $0.resolvedPath == resolved }.map(\.pid)
            if !symlinked.isEmpty { return symlinked }
        }
        if let bid = icon.bundleIdentifier, !bid.isEmpty {
            let byBundle = apps.filter { $0.bundleIdentifier == bid }.map(\.pid)
            if !byBundle.isEmpty { return byBundle }
        }
        if icon.url == nil, let title = icon.title, !title.isEmpty {
            let finderMatches = apps.filter {
                $0.bundleIdentifier == "com.apple.finder"
                    && ($0.localizedName == title || title == "Finder" || title == "访达")
            }.map(\.pid)
            if !finderMatches.isEmpty { return finderMatches }
        }
        return []
    }
}

// MARK: - 悬停面板与窗口预览卡片 UI

private final class DockPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class DockPreviewRowView: NSView {
    override var isFlipped: Bool { true }
    override var allowsVibrancy: Bool { false }
}

/// 禁用 Vibrancy 的标题文本，防止父图层执行 CoreAnimation 透明度/位移过渡期间因离屏光栅化丢失 plusD 滤镜而产生灰→黑亮度闪烁。
private final class NonVibrantLabel: NSTextField {
    override var allowsVibrancy: Bool { false }
}

/// 承载一轮应用窗口并列卡片的舞台视图；切换应用时旧舞台禁用点击并淡出，新舞台居中滑入。
private final class DockPreviewStageView: NSView {
    var isInteractive = true
    override var allowsVibrancy: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isInteractive ? super.hitTest(point) : nil
    }

    static func centeredTransform(scale: CGFloat, in size: CGSize, offset: CGPoint = .zero) -> CATransform3D {
        let cx = size.width / 2
        let cy = size.height / 2
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx + offset.x, cy + offset.y, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }
}

/// 静止透明画布根视图：只允许气泡区域接收鼠标命中，其余透明空白区完全穿透。
private final class DockPreviewCanvasView: NSView {
    weak var activeBubbleHost: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let host = activeBubbleHost, host.frame.contains(point) else { return nil }
        return super.hitTest(point)
    }
}

/// GPU 阴影与毛玻璃气泡宿主视图：在静止透明窗口内部移动与伸缩，由 `shadowPath` 在 GPU 零开销渲染圆角投影，
/// 彻底省去 `NSWindow.setFrame` + `CGSInvalidateWindowShadow` 带来的 WindowServer 帧抖动与卡顿。
private final class DockPreviewBubbleHostView: NSView {
    let bubble: DockPreviewBubbleView

    override init(frame: NSRect) {
        self.bubble = DockPreviewBubbleView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.24
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        bubble.autoresizingMask = [.width, .height]
        addSubview(bubble)
        updateShadowPath()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateShadowPath()
    }

    private func updateShadowPath() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let r = DockPreviewBubbleView.bubbleCornerRadius
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        CATransaction.commit()
    }
}

/// 常驻毛玻璃气泡容器：继承 `RoundedVisualEffectView` 的真圆角遮罩与同曲线描边，并在面板平滑移动与伸缩尺寸时按物理像素居中舞台。
private final class DockPreviewBubbleView: RoundedVisualEffectView {
    static let bubbleCornerRadius: CGFloat = 14

    init(frame frameRect: NSRect) {
        super.init(frame: frameRect, cornerRadius: Self.bubbleCornerRadius)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    func insertStage(_ stage: DockPreviewStageView) {
        addSubview(stage)
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for subview in subviews where subview is DockPreviewStageView {
            let rawX = (bounds.width - subview.frame.width) / 2
            let rawY = (bounds.height - subview.frame.height) / 2
            subview.frame.origin = CGPoint(
                x: round(rawX * scale) / scale,
                y: round(rawY * scale) / scale
            )
        }
        CATransaction.commit()
    }
}

/// VSync 锁相（ProMotion 120Hz `CADisplayLink`）的气泡子视图帧与透明度插值器。
///
/// 动画全程只更新静止透明 `NSPanel` 内部的 `DockPreviewBubbleHostView.frame`，零 `NSWindow.setFrame` SkyLight IPC，
/// 零窗口 IOSurface 重分配，并在 macOS 14+ 显式请求 ProMotion 120Hz 满帧刷新率。
private final class BubbleFrameAnimator: NSObject {
    enum Curve {
        case fluentOut
        case easeIn

        func evaluate(_ t: Double) -> CGFloat {
            switch self {
            case .fluentOut:
                return CGFloat(1.0 - pow(1.0 - t, 3.3))
            case .easeIn:
                return CGFloat(t * t)
            }
        }
    }

    private var displayLink: AnyObject?
    private var fallbackTimer: Timer?
    private var startTime: TimeInterval = 0
    private var duration: TimeInterval = 0.2
    private var fromFrame: CGRect = .zero
    private var toFrame: CGRect = .zero
    private var fromAlpha: CGFloat = 1
    private var toAlpha: CGFloat = 1
    private var curve: Curve = .fluentOut
    private weak var targetView: NSView?
    private var onComplete: (() -> Void)?

    func animate(view: NSView,
                 to targetFrame: CGRect,
                 toAlpha targetAlpha: CGFloat,
                 duration: TimeInterval,
                 curve: Curve,
                 completion: (() -> Void)? = nil) {
        stop()
        targetView = view
        fromFrame = view.frame
        toFrame = targetFrame
        fromAlpha = view.alphaValue
        toAlpha = targetAlpha
        self.duration = max(duration, 0.01)
        self.curve = curve
        self.onComplete = completion
        startTime = CACurrentMediaTime()

        if #available(macOS 14.0, *) {
            let link = view.displayLink(target: self, selector: #selector(onDisplayLinkTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let t = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                self?.step(now: CACurrentMediaTime())
            }
            RunLoop.main.add(t, forMode: .common)
            fallbackTimer = t
        }
    }

    func stop() {
        if #available(macOS 14.0, *), let link = displayLink as? CADisplayLink {
            link.invalidate()
        }
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        onComplete = nil
    }

    @objc private func onDisplayLinkTick(_ sender: AnyObject) {
        if #available(macOS 14.0, *), let link = sender as? CADisplayLink {
            step(now: link.targetTimestamp)
            return
        }
        step(now: CACurrentMediaTime())
    }

    private func step(now: TimeInterval) {
        guard let view = targetView else {
            stop()
            return
        }
        let elapsed = max(0, now - startTime)
        let rawT = min(max(elapsed / duration, 0), 1)
        if rawT >= 1.0 {
            let done = onComplete
            stop()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view.frame = toFrame
            view.alphaValue = toAlpha
            CATransaction.commit()
            done?()
            return
        }

        let p = curve.evaluate(rawT)
        let scale = max(view.window?.backingScaleFactor ?? 2.0, 1.0)
        func snap(_ value: CGFloat) -> CGFloat {
            round(value * scale) / scale
        }

        let frame = CGRect(
            x: snap(fromFrame.origin.x + (toFrame.origin.x - fromFrame.origin.x) * p),
            y: snap(fromFrame.origin.y + (toFrame.origin.y - fromFrame.origin.y) * p),
            width: snap(fromFrame.width + (toFrame.width - fromFrame.width) * p),
            height: snap(fromFrame.height + (toFrame.height - fromFrame.height) * p)
        )
        let alpha = fromAlpha + (toAlpha - fromAlpha) * p

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.frame = frame
        view.alphaValue = alpha
        CATransaction.commit()
    }
}

/// 单张 Dock 悬停窗口预览卡片：顶部标题与悬停关闭按钮 + 下方实时窗口缩略图。
private final class DockPreviewCardView: NSView {
    struct Item: Equatable {
        let windowObjectID: ObjectIdentifier
        let windowID: CGWindowID?
        let appName: String
        let displayTitle: String
        let frame: CGRect
        let displayState: WindowDisplayState
        let hasCloseButton: Bool
        let isActiveWindow: Bool
    }

    let item: Item
    private let appIcon: NSImage?
    private let onActivate: () -> Void
    private let onClose: () -> Void

    private let appIconView = NSImageView()
    private let titleLabel = NonVibrantLabel(labelWithString: "")
    private let closeButtonView = NSView()
    private let closeSymbolView = NSImageView()
    private let thumbClip = NSView()
    private let imageContentView = NSView()
    private var currentThumbnail: NSImage?
    private let placeholderIcon = NSImageView()
    private let badgeView = NSImageView()

    private var trackingArea: NSTrackingArea?
    private var isCardHovered = false
    private var isCloseHovered = false
    private var isPressed = false
    private var pressedOnClose = false

    init(item: Item,
         appIcon: NSImage?,
         size: CGSize,
         onActivate: @escaping () -> Void,
         onClose: @escaping () -> Void) {
        self.item = item
        self.appIcon = appIcon
        self.onActivate = onActivate
        self.onClose = onClose
        super.init(frame: NSRect(origin: .zero, size: size))

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        appIconView.image = appIcon
        appIconView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(appIconView)

        titleLabel.stringValue = item.displayTitle
        titleLabel.font = .systemFont(ofSize: 12.5, weight: item.isActiveWindow ? .medium : .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.toolTip = "\(item.appName) — \(item.displayTitle)"
        addSubview(titleLabel)

        closeButtonView.wantsLayer = true
        closeButtonView.layer?.cornerRadius = 5
        closeButtonView.layer?.cornerCurve = .continuous
        closeButtonView.isHidden = true
        let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
        closeSymbolView.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭窗口")?
            .withSymbolConfiguration(cfg)
        closeSymbolView.imageScaling = .scaleProportionallyDown
        closeSymbolView.contentTintColor = .secondaryLabelColor
        closeButtonView.addSubview(closeSymbolView)
        addSubview(closeButtonView)

        thumbClip.wantsLayer = true
        thumbClip.layer?.cornerRadius = 8
        thumbClip.layer?.cornerCurve = .continuous
        thumbClip.layer?.masksToBounds = true
        thumbClip.layer?.backgroundColor = NSColor.gray.withAlphaComponent(0.16).cgColor

        imageContentView.wantsLayer = true
        imageContentView.layer?.contentsGravity = .resizeAspectFill
        imageContentView.layer?.cornerRadius = 8
        imageContentView.layer?.cornerCurve = .continuous
        imageContentView.layer?.masksToBounds = true
        thumbClip.addSubview(imageContentView)

        placeholderIcon.image = appIcon
        placeholderIcon.imageScaling = .scaleProportionallyUpOrDown
        placeholderIcon.alphaValue = 0.55
        thumbClip.addSubview(placeholderIcon)

        if let symbol = item.displayState.badgeSymbol {
            badgeView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            badgeView.contentTintColor = .white
            badgeView.wantsLayer = true
            badgeView.layer?.cornerRadius = 9
            badgeView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
            badgeView.layer?.masksToBounds = true
            badgeView.toolTip = item.displayState.badgeTooltip
            thumbClip.addSubview(badgeView)
        }

        addSubview(thumbClip)
        refreshAppearance()
        loadThumbnail()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    /// 非激活型面板必须返回 true，确保首次左键点击直接触发窗口切换，而不会被吞作「先激活面板」。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var allowsVibrancy: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 返回固定 sRGB 标题与图标色，彻底避开 NSVisualEffectView 动态 Vibrancy 滤镜在 CA 动画始末的明暗跳变。
    private func resolvedForegroundColor(emphasized: Bool) -> NSColor {
        if isDarkAppearance {
            return emphasized
                ? NSColor(srgbRed: 0.96, green: 0.96, blue: 0.98, alpha: 0.96)
                : NSColor(srgbRed: 0.86, green: 0.87, blue: 0.90, alpha: 0.76)
        } else {
            return emphasized
                ? NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.95)
                : NSColor(srgbRed: 0.22, green: 0.24, blue: 0.28, alpha: 0.78)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        let hPad = DockPreviewLayout.cardHPadding
        let vPad = DockPreviewLayout.cardVPadding
        let titleH = DockPreviewLayout.titleHeight
        let gap = DockPreviewLayout.titleGap
        let w = bounds.width, h = bounds.height

        let iconSide: CGFloat = 15
        let titleY = h - vPad - titleH
        appIconView.frame = NSRect(x: hPad,
                                   y: titleY + (titleH - iconSide) / 2,
                                   width: iconSide, height: iconSide)

        let closeSide: CGFloat = 18
        closeButtonView.frame = NSRect(x: w - hPad - closeSide,
                                       y: titleY + (titleH - closeSide) / 2,
                                       width: closeSide, height: closeSide)
        closeSymbolView.frame = closeButtonView.bounds.insetBy(dx: 3, dy: 3)

        let showClose = isCardHovered && item.hasCloseButton
        let titleX = hPad + iconSide + 5
        let titleRight = showClose ? (closeButtonView.frame.minX - 4) : (w - hPad)
        titleLabel.frame = NSRect(x: titleX,
                                  y: titleY + 1,
                                  width: max(0, titleRight - titleX),
                                  height: titleH - 1)

        thumbClip.frame = NSRect(x: hPad,
                                 y: vPad,
                                 width: max(0, w - hPad * 2),
                                 height: max(0, h - vPad * 2 - titleH - gap))
        layoutThumbnail()

        if badgeView.superview != nil {
            let s: CGFloat = 18
            badgeView.frame = NSRect(x: thumbClip.bounds.maxX - s - 5,
                                     y: thumbClip.bounds.minY + 5,
                                     width: s, height: s)
        }
    }

    private func layoutThumbnail() {
        let clip = thumbClip.bounds
        guard clip.width > 0, clip.height > 0 else { return }

        let iconSide = min(clip.width, clip.height) * 0.42
        placeholderIcon.frame = NSRect(x: (clip.width - iconSide) / 2,
                                       y: (clip.height - iconSide) / 2,
                                       width: iconSide, height: iconSide)
        imageContentView.frame = clip

        guard let image = currentThumbnail, image.size.width > 0, image.size.height > 0 else {
            imageContentView.layer?.contents = nil
            placeholderIcon.isHidden = false
            return
        }
        placeholderIcon.isHidden = true
        imageContentView.layer?.contents = image
    }

    private func applyThumbnailImage(_ image: NSImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        currentThumbnail = image
        placeholderIcon.isHidden = true
        imageContentView.layer?.contents = image
        CATransaction.commit()
    }

    private func loadThumbnail() {
        guard let targetID = item.windowID else { return }
        if let cached = ThumbnailStore.shared.cachedImage(for: targetID) {
            applyThumbnailImage(cached)
            needsLayout = true
            // 已最小化窗口的像素不会在后台变化，无需重抓；可见窗口延后到面板滑移动画稳定后再静默刷新，避免动画中途换图闪动
            guard item.displayState != .minimized else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [weak self] in
                guard let self, self.window != nil, self.item.windowID == targetID else { return }
                ThumbnailStore.shared.thumbnail(for: targetID, maxAge: 2.5) { [weak self] wid, image in
                    guard let self, self.item.windowID == wid, let image, image !== self.currentThumbnail else { return }
                    self.applyThumbnailImage(image)
                }
            }
            return
        }

        ThumbnailStore.shared.thumbnail(for: targetID) { [weak self] wid, image in
            guard let self, self.item.windowID == wid, let image else { return }
            self.applyThumbnailImage(image)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        updateHoverState(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHoverState(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard isCardHovered || isCloseHovered else { return }
        isCardHovered = false
        isCloseHovered = false
        needsLayout = true
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        isPressed = true
        pressedOnClose = item.hasCloseButton && !closeButtonView.isHidden && closeButtonView.frame.contains(local)
        refreshAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let wasPressed = isPressed
        let wasClose = pressedOnClose
        isPressed = false
        pressedOnClose = false
        updateHoverState(with: event)

        guard wasPressed, bounds.contains(local) else { return }
        if wasClose {
            if closeButtonView.frame.contains(local) {
                onClose()
            }
        } else {
            onActivate()
        }
    }

    private func updateHoverState(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        applyLocalHoverPoint(local)
    }

    /// 用屏幕全局坐标同步卡片及右上角关闭按钮的悬停高亮（非激活、非 key 面板下仍 100% 可靠）。
    func syncHover(screenPoint: CGPoint) {
        guard let window else { return }
        let inWindow = window.convertPoint(fromScreen: screenPoint)
        let local = convert(inWindow, from: nil)
        applyLocalHoverPoint(local)
    }

    private func applyLocalHoverPoint(_ local: CGPoint) {
        let inside = bounds.contains(local)
        let overClose = inside && item.hasCloseButton && closeButtonView.frame.contains(local)
        if isCardHovered != inside || isCloseHovered != overClose {
            isCardHovered = inside
            isCloseHovered = overClose
            needsLayout = true
            refreshAppearance()
        }
    }

    private func refreshAppearance() {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))

        let showClose = isCardHovered && item.hasCloseButton
        closeButtonView.isHidden = !showClose
        if showClose {
            closeButtonView.layer?.backgroundColor = isCloseHovered
                ? NSColor.systemRed.withAlphaComponent(isPressed && pressedOnClose ? 0.98 : 0.86).cgColor
                : NSColor.gray.withAlphaComponent(0.16).cgColor
            closeSymbolView.contentTintColor = isCloseHovered ? .white : resolvedForegroundColor(emphasized: false)
        }

        if isCardHovered {
            let alpha: CGFloat = (isPressed && !pressedOnClose) ? 0.24 : 0.15
            layer?.borderWidth = 2
            layer?.borderColor = NSColor.controlAccentColor.cgColor
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(alpha).cgColor
            titleLabel.textColor = resolvedForegroundColor(emphasized: true)
        } else if item.isActiveWindow {
            layer?.borderWidth = 1
            layer?.borderColor = (isDarkAppearance
                ? NSColor.white.withAlphaComponent(0.24)
                : NSColor.black.withAlphaComponent(0.14)).cgColor
            layer?.backgroundColor = (isDarkAppearance
                ? NSColor.white.withAlphaComponent(0.09)
                : NSColor.black.withAlphaComponent(0.05)).cgColor
            titleLabel.textColor = resolvedForegroundColor(emphasized: true)
        } else {
            layer?.borderWidth = 0
            layer?.borderColor = NSColor.clear.cgColor
            layer?.backgroundColor = (isDarkAppearance
                ? NSColor.white.withAlphaComponent(0.05)
                : NSColor.black.withAlphaComponent(0.025)).cgColor
            titleLabel.textColor = resolvedForegroundColor(emphasized: false)
        }

        CATransaction.commit()
    }
}

// MARK: - Dock 悬停窗口预览控制器

/// 监听鼠标悬停在 Dock 应用图标上，仿 Windows 任务栏将应用的所有已打开窗口并列预览，支持点击直达或关闭单窗。
///
/// 工程约束：
/// - 只使用 `NSEvent` 只读全局/本地监听与低频存活定时器，绝不挂载可拦截鼠标的 `CGEventTap`。
/// - 所有 AX 命中探测都在 `AXWorker.shared.queue` 上执行，且先用零 IPC 的 `processID == dockPID` 过滤非 Dock 元素。
final class DockHoverPreviewController {
    private static let enabledKey = "previewOnDockHover"
    static var isEnabled = UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: enabledKey)
            onEnabledChanged?(isEnabled)
        }
    }
    fileprivate static var onEnabledChanged: ((Bool) -> Void)?

    /// 首次悬停延迟（防掠过 Dock 误闪）与已开面板后横向滑到相邻图标的快速切换延迟
    static let initialHoverDelay: DispatchTimeInterval = .milliseconds(280)
    static let scrubSwitchDelay: DispatchTimeInterval = .milliseconds(65)
    static let hideGraceDelay: DispatchTimeInterval = .milliseconds(180)
    static let probeThrottleInterval: TimeInterval = 0.045
    private static let appearDuration: TimeInterval = 0.20
    private static let switchDuration: TimeInterval = 0.22
    private static let hideDuration: TimeInterval = 0.15

    private struct DockHitResult: Equatable {
        let identity: DockIconIdentity
        /// AppKit 屏幕坐标系下的图标位置
        let iconRect: CGRect
    }

    private var globalMoveMonitor: Any?
    private var globalClickMonitor: Any?
    private var localEventMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []

    /// 外部可注入判断（例如 `Option+Tab` 切换器正在显示时不弹出 Dock 预览）
    var isSuppressedBySwitcher: () -> Bool = { false }

    private var panel: DockPreviewPanel?
    private var canvasView: DockPreviewCanvasView?
    private var bubbleHost: DockPreviewBubbleHostView?
    private var bubbleView: DockPreviewBubbleView?
    private var activeStageView: DockPreviewStageView?
    private let frameAnimator = BubbleFrameAnimator()
    private var cardViews: [DockPreviewCardView] = []
    private var displayedIdentity: DockIconIdentity?
    private var displayedIconRect: CGRect = .zero
    private var displayedTargetFrame: CGRect = .zero
    private var displayedEdge: DockEdge = .bottom
    private var displayedItems: [DockPreviewCardView.Item] = []
    private var displayedWindows: [AXWindow] = []
    private var isClosingPanel = false
    private var isTransitioningPanel = false
    private var panelAnimationGeneration: UInt64 = 0

    /// 当前气泡在屏幕全局坐标系下的实时矩形
    private var currentBubbleScreenFrame: CGRect {
        guard let panel, let bubbleHost else { return displayedTargetFrame }
        let origin = panel.frame.origin
        let local = bubbleHost.frame
        return CGRect(x: origin.x + local.origin.x,
                      y: origin.y + local.origin.y,
                      width: local.width,
                      height: local.height)
    }

    private func updateMousePassthrough(at mouseScreenPoint: CGPoint) {
        guard let panel else { return }
        if isClosingPanel {
            if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
            return
        }
        let activeZone = currentBubbleScreenFrame.union(displayedTargetFrame).insetBy(dx: -10, dy: -10)
        let shouldIgnore = !activeZone.contains(mouseScreenPoint)
        if panel.ignoresMouseEvents != shouldIgnore {
            panel.ignoresMouseEvents = shouldIgnore
        }
    }

    private var pendingIdentity: DockIconIdentity?
    private var pendingHit: DockHitResult?
    private var showWorkItem: DispatchWorkItem?
    private var hideWorkItem: DispatchWorkItem?
    private var watchdogTimer: Timer?

    /// 点击 Dock 图标后抑制同一图标立即再次弹出悬停预览，移开该图标后自动解除
    private var suppressedIconKey: String?
    private var suppressAllUntil = DispatchTime(uptimeNanoseconds: 0)

    /// AX 命中探测节流状态（全部主线程读写）
    private var probeInFlight = false
    private var probeThrottleScheduled = false
    private var lastProbeTime: TimeInterval = 0
    private var queuedProbePoint: CGPoint?
    private var probeGeneration: UInt64 = 0

    /// 路径 → BundleID 轻量缓存，避免每次悬停重复解析磁盘 Info.plist
    private static let bundleCacheLock = NSLock()
    private static var bundleIDByPath: [String: String] = [:]

    var isVisible: Bool { panel != nil && !isClosingPanel }

    func start() {
        guard globalMoveMonitor == nil else { return }

        Self.onEnabledChanged = { [weak self] enabled in
            if !enabled { self?.dismiss(animated: false) }
        }

        globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            self?.handleMouseMoved()
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged]
        ) { [weak self] event in
            self?.handleExternalMouseClickOrDrag(type: event.type)
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .keyDown]) { [weak self] event in
            guard let self, self.panel != nil else { return event }
            if event.type == .keyDown {
                self.dismiss(animated: false)
                return event
            }
            self.handleLocalMouseMoved()
            return event
        }

        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                if name == NSWorkspace.activeSpaceDidChangeNotification {
                    self.dismiss(animated: false)
                } else {
                    self.refreshVisiblePreviewIfNeeded()
                }
            }
            workspaceObservers.append(token)
        }

        let previousOnChange = WindowStore.shared.onChange
        WindowStore.shared.onChange = { [weak self] in
            previousOnChange?()
            self?.refreshVisiblePreviewIfNeeded()
        }
    }

    func stop() {
        if let globalMoveMonitor { NSEvent.removeMonitor(globalMoveMonitor) }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        if let localEventMonitor { NSEvent.removeMonitor(localEventMonitor) }
        globalMoveMonitor = nil
        globalClickMonitor = nil
        localEventMonitor = nil
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
        dismiss(animated: false)
    }

    deinit { stop() }

    // MARK: - 外部中断与收起

    /// 仅在有已展开面板或待触发计时器时执行收起，供高频键盘事件极速旁路调用。
    func dismissIfActive() {
        guard (panel != nil && !isClosingPanel) || showWorkItem != nil else { return }
        dismiss(animated: false)
    }

    func dismiss(animated: Bool = true) {
        probeGeneration &+= 1
        panelAnimationGeneration &+= 1
        let animGen = panelAnimationGeneration
        queuedProbePoint = nil
        cancelShowTimer()
        cancelHideTimer()
        stopWatchdog()
        pendingIdentity = nil
        pendingHit = nil
        displayedIdentity = nil
        displayedItems = []
        displayedWindows = []
        cardViews = []

        guard let activePanel = panel else {
            isClosingPanel = false
            return
        }

        if animated, let host = bubbleHost {
            isClosingPanel = true
            isTransitioningPanel = false
            activePanel.ignoresMouseEvents = true
            let offset = DockPreviewLayout.flyoutOffset(for: displayedEdge, distance: 8)
            let exitLocalFrame = host.frame.offsetBy(dx: offset.x, dy: offset.y)
            if let stage = activeStageView {
                stage.isInteractive = false
            }
            frameAnimator.animate(
                view: host,
                to: exitLocalFrame,
                toAlpha: 0,
                duration: Self.hideDuration,
                curve: .easeIn
            ) { [weak self] in
                guard let self, self.panelAnimationGeneration == animGen, self.isClosingPanel else { return }
                self.isClosingPanel = false
                activePanel.orderOut(nil)
                self.panel = nil
                self.canvasView = nil
                self.bubbleHost = nil
                self.bubbleView = nil
                self.activeStageView = nil
            }
        } else {
            frameAnimator.stop()
            isClosingPanel = false
            isTransitioningPanel = false
            activePanel.orderOut(nil)
            panel = nil
            canvasView = nil
            bubbleHost = nil
            bubbleView = nil
            activeStageView = nil
        }
    }

    private func handleExternalMouseClickOrDrag(type: NSEvent.EventType) {
        // 点击了 Dock 图标或桌面其他位置：立即收起预览，并冻结当前悬停图标直到鼠标移开
        if let currentKey = displayedIdentity?.key ?? pendingIdentity?.key {
            suppressedIconKey = currentKey
        }
        let cooldown: DispatchTimeInterval = (type == .rightMouseDown) ? .milliseconds(1200) : .milliseconds(450)
        suppressAllUntil = .now() + cooldown
        dismiss(animated: false)
    }

    // MARK: - 鼠标移动处理

    private func handleLocalMouseMoved() {
        guard panel != nil, !isClosingPanel else { return }
        let mouse = NSEvent.mouseLocation
        updateMousePassthrough(at: mouse)
        syncCardHovers(at: mouse)
        let activeZone = currentBubbleScreenFrame.union(displayedTargetFrame).insetBy(dx: -8, dy: -8)
        if activeZone.contains(mouse) {
            cancelHideTimer()
            cancelShowTimer()
            pendingIdentity = nil
            pendingHit = nil
        } else {
            handleMouseMoved()
        }
    }

    private func handleMouseMoved() {
        guard Self.isEnabled,
              Permissions.accessibilityGranted,
              WindowStore.shared.isReady,
              !isSuppressedBySwitcher(),
              ActiveConsoleSession.belongsToCurrentUser(requireConsole: true)
        else {
            if panel != nil || showWorkItem != nil { dismiss(animated: false) }
            return
        }

        let appKitPoint = NSEvent.mouseLocation
        updateMousePassthrough(at: appKitPoint)
        guard let primaryMaxY = NSScreen.screens.first?.frame.maxY else { return }
        let cgPoint = CGPoint(x: appKitPoint.x, y: primaryMaxY - appKitPoint.y)

        // 鼠标已进入预览气泡内部：正在挑选窗口卡片，保持面板稳定不查 Dock
        if panel != nil, !isClosingPanel,
           currentBubbleScreenFrame.union(displayedTargetFrame).insetBy(dx: -6, dy: -6).contains(appKitPoint) {
            syncCardHovers(at: appKitPoint)
            cancelHideTimer()
            cancelShowTimer()
            pendingIdentity = nil
            pendingHit = nil
            return
        }
        if panel != nil, !isClosingPanel {
            syncCardHovers(at: appKitPoint)
        }

        let nearEdge = DockClickMinimizer.nearDockEdge(cgPoint)
        if !nearEdge {
            suppressedIconKey = nil
            cancelShowTimer()
            pendingIdentity = nil
            pendingHit = nil
            if panel != nil, !isClosingPanel {
                if DockPreviewLayout.isInsideCorridor(point: appKitPoint,
                                                      iconRect: displayedIconRect,
                                                      panelFrame: displayedTargetFrame,
                                                      edge: displayedEdge) {
                    cancelHideTimer()
                } else {
                    scheduleHide()
                }
            }
            return
        }

        requestDockProbe(at: cgPoint, primaryMaxY: primaryMaxY)
    }

    // MARK: - 后台节流 AX 命中探测

    private func requestDockProbe(at cgPoint: CGPoint, primaryMaxY: CGFloat) {
        queuedProbePoint = cgPoint
        guard !probeInFlight, !probeThrottleScheduled else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastProbeTime
        if elapsed < Self.probeThrottleInterval {
            probeThrottleScheduled = true
            let wait = Self.probeThrottleInterval - elapsed
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                self.probeThrottleScheduled = false
                guard let latest = self.queuedProbePoint,
                      let maxY = NSScreen.screens.first?.frame.maxY else { return }
                self.dispatchProbeNow(cgPoint: latest, primaryMaxY: maxY)
            }
            return
        }
        dispatchProbeNow(cgPoint: cgPoint, primaryMaxY: primaryMaxY)
    }

    private func dispatchProbeNow(cgPoint: CGPoint, primaryMaxY: CGFloat) {
        queuedProbePoint = nil
        guard let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
            .first?.processIdentifier else {
            return
        }

        probeInFlight = true
        lastProbeTime = ProcessInfo.processInfo.systemUptime
        let gen = probeGeneration

        AXWorker.shared.queue.async { [weak self] in
            let hit = Self.queryDockIconBlocking(at: cgPoint, dockPID: dockPID, primaryMaxY: primaryMaxY)
            DispatchQueue.main.async {
                guard let self else { return }
                self.probeInFlight = false
                guard self.probeGeneration == gen else { return }
                self.applyProbeResult(hit, probedCGPoint: cgPoint, primaryMaxY: primaryMaxY)

                if let nextPoint = self.queuedProbePoint,
                   let maxY = NSScreen.screens.first?.frame.maxY {
                    self.requestDockProbe(at: nextPoint, primaryMaxY: maxY)
                }
            }
        }
    }

    /// 后台线程执行：先用本地 `processID == dockPID` 过滤，对普通应用窗口零 AX IPC 开销。
    private static func queryDockIconBlocking(at point: CGPoint,
                                              dockPID: pid_t,
                                              primaryMaxY: CGFloat) -> DockHitResult? {
        var rawHit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),
                                               Float(point.x), Float(point.y),
                                               &rawHit) == .success,
              var element = rawHit,
              element.processID == dockPID
        else { return nil }

        element.setMessagingTimeout(0.25)
        var role = element.stringAttribute(kAXRoleAttribute)
        if role != kAXDockItemRole, let parent = element.elementAttribute(kAXParentAttribute),
           parent.processID == dockPID {
            parent.setMessagingTimeout(0.25)
            element = parent
            role = element.stringAttribute(kAXRoleAttribute)
        }

        guard role == kAXDockItemRole,
              element.stringAttribute(kAXSubroleAttribute) == kAXApplicationDockItemSubrole
        else { return nil }

        let url = element.axURL
        let title = element.stringAttribute(kAXTitleAttribute)
        guard url != nil || (title != nil && !title!.isEmpty) else { return nil }

        let bundleID = url.flatMap { cachedBundleIdentifier(for: $0) }
        let identity = DockIconIdentity(url: url, bundleIdentifier: bundleID, title: title)

        let axRect = element.rectAttribute()
            ?? CGRect(x: point.x - 26, y: point.y - 26, width: 52, height: 52)
        let appKitRect = CGRect(x: axRect.minX,
                                y: primaryMaxY - axRect.maxY,
                                width: max(axRect.width, 24),
                                height: max(axRect.height, 24))
        return DockHitResult(identity: identity, iconRect: appKitRect)
    }

    private static func cachedBundleIdentifier(for url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let key = url.standardizedFileURL.path
        bundleCacheLock.lock()
        if let cached = bundleIDByPath[key] {
            bundleCacheLock.unlock()
            return cached.isEmpty ? nil : cached
        }
        bundleCacheLock.unlock()

        let resolved = Bundle(url: url)?.bundleIdentifier ?? ""
        bundleCacheLock.lock()
        bundleIDByPath[key] = resolved
        bundleCacheLock.unlock()
        return resolved.isEmpty ? nil : resolved
    }

    // MARK: - 命中决策与计时状态机

    private func applyProbeResult(_ hit: DockHitResult?, probedCGPoint: CGPoint, primaryMaxY: CGFloat) {
        let currentMouse = NSEvent.mouseLocation
        updateMousePassthrough(at: currentMouse)
        if panel != nil, !isClosingPanel,
           currentBubbleScreenFrame.union(displayedTargetFrame).insetBy(dx: -6, dy: -6).contains(currentMouse) {
            cancelHideTimer()
            return
        }

        guard let hit else {
            // 未命中任何 Dock 应用图标（可能是分隔线、废纸篓、文件夹栈，或图标与预览面板之间的斜向走廊）
            suppressedIconKey = nil
            cancelShowTimer()
            pendingIdentity = nil
            pendingHit = nil

            let probedAppKit = CGPoint(x: probedCGPoint.x, y: primaryMaxY - probedCGPoint.y)
            if panel != nil, !isClosingPanel,
               DockPreviewLayout.isInsideCorridor(point: probedAppKit,
                                                  iconRect: displayedIconRect,
                                                  panelFrame: displayedTargetFrame,
                                                  edge: displayedEdge) {
                cancelHideTimer()
            } else if panel != nil, !isClosingPanel {
                scheduleHide()
            }
            return
        }

        // 鼠标移到了另一个图标：解除前一个图标的点击抑制
        if suppressedIconKey != nil, suppressedIconKey != hit.identity.key {
            suppressedIconKey = nil
        }

        guard DispatchTime.now() >= suppressAllUntil,
              suppressedIconKey != hit.identity.key
        else { return }

        // 仍然悬停在当前已展示预览的同一个图标上
        if let displayedIdentity, displayedIdentity.key == hit.identity.key,
           panel != nil, !isClosingPanel {
            cancelHideTimer()
            cancelShowTimer()
            pendingIdentity = nil
            pendingHit = nil
            return
        }

        // 已在等待同一个图标的悬停计时：仅更新最新图标坐标（兼容 Dock 放大动画稳定后的最终位置）
        if let pendingIdentity, pendingIdentity.key == hit.identity.key, showWorkItem != nil {
            pendingHit = hit
            return
        }

        // 命中了新的 Dock 应用图标
        cancelShowTimer()
        pendingIdentity = hit.identity
        pendingHit = hit

        let isAlreadyOpen = (panel != nil && !isClosingPanel)
        let delay = isAlreadyOpen ? Self.scrubSwitchDelay : Self.initialHoverDelay
        let item = DispatchWorkItem { [weak self] in
            guard let self, let targetHit = self.pendingHit else { return }
            self.showWorkItem = nil
            self.pendingIdentity = nil
            self.pendingHit = nil
            self.presentOrUpdatePreview(for: targetHit)
        }
        showWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func presentOrUpdatePreview(for hit: DockHitResult) {
        guard Self.isEnabled,
              Permissions.accessibilityGranted,
              WindowStore.shared.isReady,
              !isSuppressedBySwitcher(),
              DispatchTime.now() >= suppressAllUntil,
              suppressedIconKey != hit.identity.key,
              ActiveConsoleSession.belongsToCurrentUser(requireConsole: true)
        else { return }

        // 仅首次弹出时触发后台 SpaceProbe 异步刷新；已打开预览在图标间横向快滑时直接读缓存，避免 WindowServer IPC 抢占滑移动画帧
        let shouldRefreshSpace = (panel == nil || isClosingPanel)
        let query = WindowStore.shared.windowsForDockPreview(icon: hit.identity,
                                                             triggerSpaceRefresh: shouldRefreshSpace)
        guard !query.windows.isEmpty else {
            // 目标应用未运行或当前无打开窗口：若之前正显示其他应用的预览则平滑收起
            if panel != nil, !isClosingPanel { scheduleHide() }
            return
        }

        cancelHideTimer()
        renderPanel(for: hit, windows: query.windows, activeWindowID: query.activeWindowID, transition: .auto)
        startWatchdogIfNeeded()
    }

    /// 窗口标题变更、最小化或点击 `×` 关闭单窗后，同步刷新正在显示的并列预览。
    private func refreshVisiblePreviewIfNeeded() {
        guard let identity = displayedIdentity, panel != nil, !isClosingPanel else { return }
        let query = WindowStore.shared.windowsForDockPreview(icon: identity, triggerSpaceRefresh: false)
        guard !query.windows.isEmpty else {
            dismiss(animated: true)
            return
        }
        let updatedItems = Self.makeItems(from: query.windows, activeWindowID: query.activeWindowID)
        guard updatedItems != displayedItems else { return }
        // 面板滑移动画进行中若仅是异步 Space 状态回调（非增删窗口），延后到动画结束后再刷新，绝不中途打断动画造成闪烁
        if isTransitioningPanel, updatedItems.count == displayedItems.count {
            return
        }
        let hit = DockHitResult(identity: identity, iconRect: displayedIconRect)
        let kind: TransitionKind = (updatedItems.count != displayedItems.count) ? .morphInPlace : .instant
        renderPanel(for: hit, windows: query.windows, activeWindowID: query.activeWindowID, transition: kind)
    }

    private static func makeItems(from windows: [AXWindow],
                                  activeWindowID: CGWindowID?) -> [DockPreviewCardView.Item] {
        windows.map { win in
            let isActive = (activeWindowID != nil && win.cgWindowID == activeWindowID)
            return DockPreviewCardView.Item(
                windowObjectID: ObjectIdentifier(win),
                windowID: win.cgWindowID,
                appName: win.appName,
                displayTitle: win.displayTitle,
                frame: win.frame,
                displayState: win.displayState,
                hasCloseButton: win.hasCloseButton,
                isActiveWindow: isActive
            )
        }
    }

    // MARK: - 面板构建与仿 Windows 丝滑入场 / 跨图标滑动过渡动画

    private enum TransitionKind {
        case auto           // 自动判断：首次浮出 vs 图标 A → B 滑动切换
        case morphInPlace   // 同应用增删窗口（如点 × 关单窗）：平滑收缩面板宽度
        case instant        // 同应用仅标题或角标文字刷新：原位无感替换
    }

    private func renderPanel(for hit: DockHitResult,
                             windows: [AXWindow],
                             activeWindowID: CGWindowID?,
                             transition: TransitionKind) {
        let iconCenter = CGPoint(x: hit.iconRect.midX, y: hit.iconRect.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(iconCenter) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]

        let edge = DockPreviewLayout.detectEdge(iconRect: hit.iconRect, screenFrame: screen.frame)
        let maxContentWidth = DockPreviewLayout.maxContentWidth(
            screenFrame: screen.frame, iconRect: hit.iconRect, edge: edge
        )

        let aspects: [CGFloat] = windows.map { win in
            if let cached = ThumbnailStore.shared.cachedImage(for: win.cgWindowID),
               cached.size.height > 0 {
                return cached.size.width / cached.size.height
            }
            if win.frame.height > 0 {
                return win.frame.width / win.frame.height
            }
            return 1.6
        }

        let metrics = DockPreviewLayout.computeRow(aspects: aspects, maxContentWidth: maxContentWidth)
        let items = Self.makeItems(from: windows, activeWindowID: activeWindowID)
        let pad = DockPreviewLayout.panelPadding

        let rowView = DockPreviewRowView(frame: NSRect(x: 0, y: 0,
                                                       width: metrics.contentWidth,
                                                       height: metrics.cardHeight))
        var newCards: [DockPreviewCardView] = []
        newCards.reserveCapacity(windows.count)
        var cursorX: CGFloat = 0
        for (index, win) in windows.enumerated() {
            let size = metrics.cardSizes[index]
            let item = items[index]
            let card = DockPreviewCardView(
                item: item,
                appIcon: win.appIcon,
                size: size,
                onActivate: { [weak self] in
                    self?.activateWindowFromPreview(win)
                },
                onClose: { [weak self] in
                    self?.closeWindowFromPreview(win)
                }
            )
            card.frame = NSRect(x: cursorX, y: 0, width: size.width, height: size.height)
            rowView.addSubview(card)
            newCards.append(card)
            cursorX += size.width + DockPreviewLayout.cardSpacing
        }
        cardViews = newCards

        let stageSize = CGSize(width: metrics.viewportWidth, height: metrics.cardHeight)
        let newStage = DockPreviewStageView(frame: NSRect(origin: .zero, size: stageSize))
        newStage.wantsLayer = true

        if metrics.needsHorizontalScroll {
            let scroll = NSScrollView(frame: newStage.bounds)
            scroll.drawsBackground = false
            scroll.hasHorizontalScroller = true
            scroll.hasVerticalScroller = false
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
            scroll.documentView = rowView
            newStage.addSubview(scroll)
        } else {
            rowView.frame.origin = .zero
            newStage.addSubview(rowView)
        }

        let panelSize = CGSize(width: metrics.viewportWidth + pad * 2,
                               height: metrics.cardHeight + pad * 2)
        let targetFrame = DockPreviewLayout.panelFrame(
            panelSize: panelSize,
            iconRect: hit.iconRect,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            edge: edge
        )

        let previousIdentity = displayedIdentity
        let wasClosing = isClosingPanel
        isClosingPanel = false
        panelAnimationGeneration &+= 1
        let currentAnimGen = panelAnimationGeneration

        displayedIdentity = hit.identity
        displayedIconRect = hit.iconRect
        displayedTargetFrame = targetFrame
        displayedEdge = edge
        displayedItems = items
        displayedWindows = windows

        let glideTiming = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1.0)

        // 情形 1：已有面板（从图标 A 滑向图标 B、收起中途重新唤回、或同应用窗口数变化）
        if let existingPanel = panel, let host = bubbleHost, let bubble = bubbleView {
            let previousScreenFrame = currentBubbleScreenFrame

            // 若跨显示器、切换了 Dock 贴靠边、或极罕见地超出了当前静止画布高度，才扩充一次画布并同步平移子视图原点；
            // 常规同屏 A → B → C 横向滑动完全命中现有画布，全程 0 次 NSWindow.setFrame！
            let requiredMargin = targetFrame.insetBy(dx: -24, dy: -24)
            if !existingPanel.frame.contains(requiredMargin) {
                let expandedCanvas = existingPanel.frame.union(
                    DockPreviewLayout.stageCanvasFrame(screenFrame: screen.frame,
                                                       visibleFrame: screen.visibleFrame,
                                                       targetBubbleFrame: targetFrame,
                                                       edge: edge)
                )
                let shiftX = existingPanel.frame.minX - expandedCanvas.minX
                let shiftY = existingPanel.frame.minY - expandedCanvas.minY
                existingPanel.setFrame(expandedCanvas, display: false)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                host.frame = host.frame.offsetBy(dx: shiftX, dy: shiftY)
                CATransaction.commit()
            }

            let canvasOrigin = existingPanel.frame.origin
            let targetLocalFrame = CGRect(x: targetFrame.minX - canvasOrigin.x,
                                          y: targetFrame.minY - canvasOrigin.y,
                                          width: targetFrame.width,
                                          height: targetFrame.height)

            let oldStage = activeStageView
            for subview in bubble.subviews where subview !== oldStage && subview is DockPreviewStageView {
                subview.removeFromSuperview()
            }

            newStage.frame.origin = CGPoint(
                x: round((bubble.bounds.width - stageSize.width) / 2),
                y: round((bubble.bounds.height - stageSize.height) / 2)
            )
            bubble.insertStage(newStage)
            activeStageView = newStage
            existingPanel.orderFrontRegardless()
            updateMousePassthrough(at: NSEvent.mouseLocation)

            if transition == .instant {
                frameAnimator.stop()
                isTransitioningPanel = false
                oldStage?.removeFromSuperview()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                host.frame = targetLocalFrame
                host.alphaValue = 1
                CATransaction.commit()
                return
            }

            if wasClosing {
                oldStage?.removeFromSuperview()
                isTransitioningPanel = true
                frameAnimator.animate(
                    view: host,
                    to: targetLocalFrame,
                    toAlpha: 1,
                    duration: Self.appearDuration,
                    curve: .fluentOut
                ) { [weak self] in
                    guard let self, self.panelAnimationGeneration == currentAnimGen else { return }
                    self.isTransitioningPanel = false
                }
                return
            }

            let isIconSwitch = (previousIdentity?.key != hit.identity.key)
            let slide = isIconSwitch
                ? DockPreviewLayout.switchContentOffset(from: previousScreenFrame, to: targetFrame, edge: edge, distance: 8)
                : .zero

            if let oldStage {
                oldStage.isInteractive = false
                let shrinking = (targetFrame.width < previousScreenFrame.width - 4)
                    || (targetFrame.height < previousScreenFrame.height - 4)
                if shrinking {
                    oldStage.removeFromSuperview()
                } else {
                    Self.animateStageLayer(
                        oldStage,
                        fromTransform: CATransform3DIdentity,
                        toTransform: CATransform3DIdentity,
                        fromOpacity: 1,
                        toOpacity: 0,
                        duration: 0.08,
                        timing: CAMediaTimingFunction(name: .easeOut)
                    )
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.085) { [weak oldStage] in
                        oldStage?.removeFromSuperview()
                    }
                }
            }

            isTransitioningPanel = true
            if isIconSwitch {
                Self.animateStageLayer(
                    newStage,
                    fromTransform: DockPreviewStageView.centeredTransform(
                        scale: 1.0,
                        in: stageSize,
                        offset: slide
                    ),
                    toTransform: CATransform3DIdentity,
                    fromOpacity: 0.75,
                    toOpacity: 1,
                    duration: 0.14,
                    timing: glideTiming
                )
            }

            frameAnimator.animate(
                view: host,
                to: targetLocalFrame,
                toAlpha: 1,
                duration: Self.switchDuration,
                curve: .fluentOut
            ) { [weak self] in
                guard let self, self.panelAnimationGeneration == currentAnimGen else { return }
                self.isTransitioningPanel = false
            }
            return
        }

        // 情形 2：从隐藏状态首次弹出 —— 创建覆盖整条 Dock 预览带的静止透明画布窗口，仅驱动内部气泡宿主视图以 120Hz VSync 浮起
        let canvasFrame = DockPreviewLayout.stageCanvasFrame(
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            targetBubbleFrame: targetFrame,
            edge: edge
        )
        let targetLocalFrame = CGRect(x: targetFrame.minX - canvasFrame.minX,
                                      y: targetFrame.minY - canvasFrame.minY,
                                      width: targetFrame.width,
                                      height: targetFrame.height)
        let entranceOffset = DockPreviewLayout.flyoutOffset(for: edge, distance: 10)
        let startLocalFrame = targetLocalFrame.offsetBy(dx: entranceOffset.x, dy: entranceOffset.y)

        let canvas = DockPreviewCanvasView(frame: NSRect(origin: .zero, size: canvasFrame.size))
        canvas.wantsLayer = true

        let host = DockPreviewBubbleHostView(frame: startLocalFrame)
        host.alphaValue = 0
        newStage.frame.origin = CGPoint(x: pad, y: pad)
        host.bubble.insertStage(newStage)
        canvas.addSubview(host)
        canvas.activeBubbleHost = host

        let newPanel = DockPreviewPanel(
            contentRect: canvasFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.becomesKeyOnlyIfNeeded = true
        newPanel.acceptsMouseMovedEvents = true
        newPanel.isFloatingPanel = true
        newPanel.level = .popUpMenu
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.hidesOnDeactivate = false
        newPanel.contentView = canvas
        newPanel.setFrame(canvasFrame, display: false)
        newPanel.orderFrontRegardless()

        panel = newPanel
        canvasView = canvas
        bubbleHost = host
        bubbleView = host.bubble
        activeStageView = newStage
        isTransitioningPanel = true
        updateMousePassthrough(at: NSEvent.mouseLocation)

        frameAnimator.animate(
            view: host,
            to: targetLocalFrame,
            toAlpha: 1,
            duration: Self.appearDuration,
            curve: .fluentOut
        ) { [weak self] in
            guard let self, self.panelAnimationGeneration == currentAnimGen else { return }
            self.isTransitioningPanel = false
        }
    }

    /// 在 CoreAnimation 渲染线程执行无布局抖动的图层缩放/位移/透明度过渡，模型值始终保持终态以保证点击命中精确。
    private static func animateStageLayer(_ stage: DockPreviewStageView,
                                          fromTransform: CATransform3D,
                                          toTransform: CATransform3D,
                                          fromOpacity: Float,
                                          toOpacity: Float,
                                          duration: TimeInterval,
                                          timing: CAMediaTimingFunction) {
        guard let layer = stage.layer else { return }
        layer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = toTransform
        layer.opacity = toOpacity
        CATransaction.commit()

        let transformAnim = CABasicAnimation(keyPath: "transform")
        transformAnim.fromValue = NSValue(caTransform3D: fromTransform)
        transformAnim.toValue = NSValue(caTransform3D: toTransform)
        transformAnim.duration = duration
        transformAnim.timingFunction = timing

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = fromOpacity
        opacityAnim.toValue = toOpacity
        opacityAnim.duration = duration
        opacityAnim.timingFunction = timing

        layer.add(transformAnim, forKey: "stageTransform")
        layer.add(opacityAnim, forKey: "stageOpacity")
    }

    // MARK: - 卡片点击激活与关闭单窗

    private func activateWindowFromPreview(_ window: AXWindow) {
        if let currentKey = displayedIdentity?.key {
            suppressedIconKey = currentKey
        }
        suppressAllUntil = .now() + .milliseconds(350)
        dismiss(animated: false)
        WindowStore.shared.activate(window)
    }

    private func closeWindowFromPreview(_ window: AXWindow) {
        let element = window.axElement
        // 乐观从当前并列预览里移除该卡片；真正的窗口销毁仍由 AXObserver / 对账收口
        let remaining = displayedWindows.filter { $0 !== window }
        if remaining.isEmpty {
            dismiss(animated: true)
        } else if let identity = displayedIdentity {
            let activeID = displayedItems.first(where: \.isActiveWindow)?.windowID
            renderPanel(for: DockHitResult(identity: identity, iconRect: displayedIconRect),
                        windows: remaining,
                        activeWindowID: activeID,
                        transition: .morphInPlace)
        }

        AXWorker.shared.queue.async {
            element.setMessagingTimeout(0.25)
            guard let closeBtn = element.elementAttribute(kAXCloseButtonAttribute) else { return }
            closeBtn.setMessagingTimeout(0.25)
            _ = closeBtn.perform(kAXPressAction)
        }
    }

    // MARK: - 隐藏延时与低频存活巡检（仅面板可见期间运行，空闲 0 开销）

    private func scheduleHide() {
        guard panel != nil, !isClosingPanel, hideWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hideWorkItem = nil
            self.dismiss(animated: true)
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideGraceDelay, execute: item)
    }

    private func cancelShowTimer() {
        showWorkItem?.cancel()
        showWorkItem = nil
    }

    private func cancelHideTimer() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
    }

    private func startWatchdogIfNeeded() {
        guard watchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 0.22, repeats: true) { [weak self] _ in
            self?.pollPointerWhileVisible()
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    private func pollPointerWhileVisible() {
        guard panel != nil, !isClosingPanel else { stopWatchdog(); return }
        guard Self.isEnabled,
              !isSuppressedBySwitcher(),
              ActiveConsoleSession.belongsToCurrentUser(requireConsole: true)
        else {
            dismiss(animated: false)
            return
        }
        let mouse = NSEvent.mouseLocation
        updateMousePassthrough(at: mouse)
        syncCardHovers(at: mouse)
        if !DockPreviewLayout.isInsideCorridor(point: mouse,
                                               iconRect: displayedIconRect,
                                               panelFrame: displayedTargetFrame,
                                               edge: displayedEdge) {
            scheduleHide()
        }
    }

    private func syncCardHovers(at screenPoint: CGPoint) {
        for card in cardViews {
            card.syncHover(screenPoint: screenPoint)
        }
    }
}
