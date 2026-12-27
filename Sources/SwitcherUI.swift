import AppKit

/// 非激活型面板：可获得键盘焦点但不抢占前台应用。
///
/// CGEventTap 模式下面板**不需要**成为 key window（事件从 tap 直接来），
/// 此时 `acceptsKey` 为 false，连带消除了 `didResignKey` 这条泄漏路径。
/// Carbon 降级模式下必须成为 key 才能收到键盘事件。
final class SwitcherPanel: NSPanel {
    var acceptsKey = false
    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }
}

/// 真圆角毛玻璃容器：通过九宫格 `maskImage` 将 WindowServer 的 `.behindWindow` 背景模糊层与窗口阴影一并裁切为圆角，
/// 彻底消除无边框面板在亮色背景上露出的四个直角三角形白边，并用零 CPU 位图开销的 GPU 图层绘制 1pt 圆角描边。
class RoundedVisualEffectView: NSVisualEffectView {
    private final class BorderOverlayView: NSView {
        let cornerRadius: CGFloat

        init(frame: NSRect, cornerRadius: CGFloat) {
            self.cornerRadius = cornerRadius
            super.init(frame: frame)
            wantsLayer = true
            layer?.cornerRadius = cornerRadius
            layer?.borderWidth = 1.0
            updateBorderColor()
        }

        required init?(coder: NSCoder) { fatalError("not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateBorderColor()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateBorderColor()
        }

        private func updateBorderColor() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            var resolved: CGColor = NSColor.gray.withAlphaComponent(0.35).cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                resolved = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
            }
            layer?.borderColor = resolved
            CATransaction.commit()
        }
    }

    let cornerRadius: CGFloat
    private let borderOverlay: BorderOverlayView
    private var reorderingBorder = false

    init(frame frameRect: NSRect, cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        self.borderOverlay = BorderOverlayView(frame: NSRect(origin: .zero, size: frameRect.size),
                                               cornerRadius: cornerRadius)
        super.init(frame: frameRect)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        maskImage = Self.makeRoundedMaskImage(radius: cornerRadius)

        borderOverlay.autoresizingMask = [.width, .height]
        addSubview(borderOverlay)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard !reorderingBorder, subview !== borderOverlay, borderOverlay.superview === self else { return }
        reorderingBorder = true
        borderOverlay.removeFromSuperview()
        addSubview(borderOverlay)
        reorderingBorder = false
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderOverlay.frame = bounds
        CATransaction.commit()
    }

    private static func makeRoundedMaskImage(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 2
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

// MARK: - 窗口卡片

final class WindowCardView: NSView {
    static let hPadding: CGFloat = 6
    static let vPadding: CGFloat = 6
    static let titleHeight: CGFloat = 19
    static let titleGap: CGFloat = 5
    static let titleIconSize: CGFloat = 16
    static let minThumbWidth: CGFloat = 110
    static let maxThumbWidth: CGFloat = 290
    static let defaultThumbnailHeight: CGFloat = 150

    /// 呼出面板时冻结的展示数据；不直接保留可变的 AXWindow。
    let entry: SwitcherSession.Card

    private let thumbClip = NSView()
    private let imageView = NSImageView()
    private let placeholderIcon = NSImageView()
    private let badgeView = NSImageView()
    private let appIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    var thumbnailHeight: CGFloat = WindowCardView.defaultThumbnailHeight {
        didSet { invalidateIntrinsicContentSize() }
    }

    /// 宽高比优先用已缓存缩略图的实际比例，其次用窗口 frame，最后兜底 16:10
    private var thumbAspect: CGFloat {
        let candidateImage = imageView.image ?? cachedThumbnailForSizing
        if let image = candidateImage, image.size.height > 0 {
            return image.size.width / image.size.height
        }
        if entry.frame.height > 0 { return entry.frame.width / entry.frame.height }
        return 1.6
    }

    private var cachedThumbnailForSizing: NSImage? {
        switch entry.thumbnailSource {
        case .window(let wid):
            return ThumbnailStore.shared.cachedImage(for: wid)
        case .activeBrowserTab(let wid, let tabKey):
            return ThumbnailStore.shared.cachedImage(for: wid)
                ?? ThumbnailStore.shared.cachedTabImage(for: tabKey)
        case .backgroundBrowserTab(let tabKey):
            return ThumbnailStore.shared.cachedTabImage(for: tabKey)
        }
    }

    private var thumbWidth: CGFloat {
        min(max(thumbnailHeight * thumbAspect, Self.minThumbWidth), Self.maxThumbWidth)
    }

    /// 标题行在预览图**上方**，所以卡片高度要把它算进去
    override var intrinsicContentSize: NSSize {
        NSSize(width: thumbWidth + Self.hPadding * 2,
               height: Self.vPadding * 2 + Self.titleHeight + Self.titleGap + thumbnailHeight)
    }

    init(entry: SwitcherSession.Card) {
        self.entry = entry
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor

        // 标题行：应用图标 + 窗口标题，放在预览图上方
        appIconView.image = entry.appIcon
        appIconView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(appIconView)

        titleLabel.stringValue = entry.displayTitle
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.toolTip = "\(entry.appName) — \(entry.displayTitle)"
        addSubview(titleLabel)

        thumbClip.wantsLayer = true
        thumbClip.layer?.cornerRadius = 8
        thumbClip.layer?.masksToBounds = true
        thumbClip.layer?.backgroundColor = NSColor.gray.withAlphaComponent(0.15).cgColor

        imageView.imageScaling = .scaleProportionallyUpOrDown
        thumbClip.addSubview(imageView)

        // 抓不到缩略图时的兜底：居中的大号应用图标，比一块灰色信息量高得多
        placeholderIcon.image = entry.appIcon
        placeholderIcon.imageScaling = .scaleProportionallyUpOrDown
        placeholderIcon.alphaValue = 0.55
        thumbClip.addSubview(placeholderIcon)

        if let symbol = entry.badgeOverride?.symbol ?? entry.displayState.badgeSymbol {
            badgeView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            badgeView.contentTintColor = .white
            badgeView.wantsLayer = true
            badgeView.layer?.cornerRadius = 9
            badgeView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
            badgeView.layer?.masksToBounds = true
            badgeView.toolTip = entry.badgeOverride?.tooltip ?? entry.displayState.badgeTooltip
            thumbClip.addSubview(badgeView)
        }

        addSubview(thumbClip)

        loadThumbnail()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height

        // 自上而下：标题行 → 预览图
        let icon = Self.titleIconSize
        let titleY = h - Self.vPadding - Self.titleHeight
        appIconView.frame = NSRect(x: Self.hPadding,
                                   y: titleY + (Self.titleHeight - icon) / 2,
                                   width: icon, height: icon)
        let titleX = Self.hPadding + icon + 5
        titleLabel.frame = NSRect(x: titleX, y: titleY,
                                  width: max(0, w - titleX - Self.hPadding),
                                  height: Self.titleHeight)

        thumbClip.frame = NSRect(x: Self.hPadding, y: Self.vPadding,
                                 width: w - Self.hPadding * 2,
                                 height: max(0, h - Self.vPadding * 2 - Self.titleHeight - Self.titleGap))
        layoutThumbnail()

        if badgeView.superview != nil {
            let s: CGFloat = 18
            badgeView.frame = NSRect(x: thumbClip.bounds.maxX - s - 5,
                                     y: thumbClip.bounds.minY + 5, width: s, height: s)
        }
    }

    /// 预览图铺满卡片（保持宽高比，多余部分裁掉）
    private func layoutThumbnail() {
        let clip = thumbClip.bounds
        guard clip.width > 0, clip.height > 0 else { return }

        let iconSide = min(clip.width, clip.height) * 0.42
        placeholderIcon.frame = NSRect(x: (clip.width - iconSide) / 2,
                                       y: (clip.height - iconSide) / 2,
                                       width: iconSide, height: iconSide)

        guard let image = imageView.image, image.size.width > 0, image.size.height > 0 else {
            imageView.frame = clip
            placeholderIcon.isHidden = false
            return
        }
        placeholderIcon.isHidden = true
        let imageAspect = image.size.width / image.size.height
        var f = clip
        if imageAspect > clip.width / clip.height {
            f.size.height = clip.width / imageAspect     // 图更宽：高度溢出，垂直居中裁切
            f.origin.y = (clip.height - f.size.height) / 2
        } else {
            f.size.width = clip.height * imageAspect     // 图更高：宽度溢出，水平居中裁切
            f.origin.x = (clip.width - f.size.width) / 2
        }
        imageView.frame = f
    }

    private func loadThumbnail() {
        let source = entry.thumbnailSource
        switch source {
        case .window(let targetID):
            ThumbnailStore.shared.thumbnail(for: targetID) { [weak self] _, image in
                guard let self, self.entry.thumbnailSource == source, let image else { return }
                self.imageView.image = image
                self.needsLayout = true
            }
        case .activeBrowserTab(let windowID, let tabKey):
            ThumbnailStore.shared.activeTabThumbnail(windowID: windowID, tabKey: tabKey) { [weak self] image in
                guard let self, self.entry.thumbnailSource == source, let image else { return }
                self.imageView.image = image
                self.needsLayout = true
            }
        case .backgroundBrowserTab(let tabKey):
            if let image = ThumbnailStore.shared.cachedTabImage(for: tabKey) {
                imageView.image = image
                needsLayout = true
            }
        }
    }

    func setHighlighted(_ highlighted: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.borderWidth = highlighted ? 2 : 0
        layer?.borderColor = highlighted ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
        layer?.backgroundColor = (highlighted ? NSColor.controlAccentColor.withAlphaComponent(0.14)
                                              : NSColor.white.withAlphaComponent(0.06)).cgColor
        titleLabel.textColor = highlighted ? .labelColor : .secondaryLabelColor
        CATransaction.commit()
    }
}

// MARK: - 扁平网格

/// 按 MRU 顺序平铺所有窗口卡片的网格。
///
/// 取代了旧的「按应用分组 + 手工测量换行」结构：分组会打断 MRU 顺序，
/// 两者语义天然冲突。窗口过多时由外层 NSScrollView 接管，不再截断列表。
final class WindowGridView: NSView {
    let cards: [WindowCardView]
    private let hSpacing: CGFloat = 10
    private let vSpacing: CGFloat = 12

    /// 每行包含的卡片**下标**，`layoutCards` 计算后填充。
    /// 存下标而不是视图引用，是为了让上下键的跨行导航能直接算出目标 selectedIndex。
    private var rows: [[Int]] = []

    init(cards: [WindowCardView]) {
        self.cards = cards
        super.init(frame: .zero)
        cards.forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override var isFlipped: Bool { true }   // 自上而下排布，行序与 MRU 顺序一致

    /// 按 maxWidth 做流式换行，写入各卡片 frame，返回内容尺寸
    @discardableResult
    func layoutCards(maxWidth: CGFloat) -> NSSize {
        rows = []
        var current: [Int] = []
        var currentWidth: CGFloat = 0

        for (i, card) in cards.enumerated() {
            let w = card.intrinsicContentSize.width
            if !current.isEmpty, currentWidth + hSpacing + w > maxWidth {
                rows.append(current)
                current = []; currentWidth = 0
            }
            currentWidth += (current.isEmpty ? 0 : hSpacing) + w
            current.append(i)
        }
        if !current.isEmpty { rows.append(current) }

        var y: CGFloat = 0
        var contentWidth: CGFloat = 0
        for row in rows {
            let rowHeight = row.map { cards[$0].intrinsicContentSize.height }.max() ?? 0
            var x: CGFloat = 0
            for i in row {
                let size = cards[i].intrinsicContentSize
                cards[i].frame = NSRect(x: x, y: y + (rowHeight - size.height),
                                        width: size.width, height: size.height)
                x += size.width + hSpacing
            }
            contentWidth = max(contentWidth, x - hSpacing)
            y += rowHeight + vSpacing
        }
        let contentHeight = max(0, y - vSpacing)
        frame = NSRect(x: 0, y: 0, width: contentWidth, height: contentHeight)
        return NSSize(width: contentWidth, height: contentHeight)
    }

    /// 单行时的自然宽度（用于决定面板要不要换行）
    func singleRowWidth() -> CGFloat {
        cards.reduce(CGFloat(0)) { $0 + $1.intrinsicContentSize.width }
            + CGFloat(max(cards.count - 1, 0)) * hSpacing
    }

    func rowHeight() -> CGFloat {
        (cards.first?.intrinsicContentSize.height ?? 0) + vSpacing
    }

    func rowCount() -> Int { rows.count }

    // MARK: - 跨行导航（上下键）

    /// 某张卡片位于第几行
    func rowIndex(ofCard index: Int) -> Int? {
        rows.firstIndex { $0.contains(index) }
    }

    /// 在目标行里挑水平中心最接近 `centerX` 的卡片。
    /// 卡片宽度不一（按窗口宽高比算），所以不能简单沿用列号，必须按几何位置就近匹配。
    func card(inRow row: Int, nearestTo centerX: CGFloat) -> Int? {
        guard rows.indices.contains(row) else { return nil }
        return rows[row].min { a, b in
            abs(cards[a].frame.midX - centerX) < abs(cards[b].frame.midX - centerX)
        }
    }
}
