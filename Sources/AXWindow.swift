import AppKit
import ApplicationServices

/// 窗口的显示状态。
///
/// 旧实现把 `kCGWindowIsOnscreen == false` 同时当作「最小化」和「在其他 Space」，
/// 角标语义是错的。这里把它们彻底拆开。
enum WindowDisplayState {
    case visible        // 当前 Space 上可见
    case minimized      // kAXMinimized == true
    case appHidden      // 所属 app 被 Cmd+H 隐藏
    case otherSpace     // 未最小化、app 未隐藏，但不在当前 Space
    case fullscreen     // 独占全屏空间

    var badgeSymbol: String? {
        switch self {
        case .visible:    return nil
        case .minimized:  return "minus.circle.fill"
        case .appHidden:  return "eye.slash.fill"
        case .otherSpace: return "square.on.square"
        case .fullscreen: return "arrow.up.left.and.arrow.down.right"
        }
    }

    var badgeTooltip: String? {
        switch self {
        case .visible:    return nil
        case .minimized:  return "已最小化 — 确认后自动恢复"
        case .appHidden:  return "应用已隐藏 — 确认后自动显示"
        case .otherSpace: return "在其他桌面空间 — 确认后自动切换"
        case .fullscreen: return "全屏空间"
        }
    }
}

/// 一次 AX 枚举得到的窗口原始观测值（值类型，可跨线程传递）。
///
/// AX 调用只能在后台线程做，所以枚举产出这个不可变快照，再回到主线程套用到 `AXWindow` 上。
struct AXWindowSnapshot {
    let element: AXUIElement
    let title: String
    let role: String?
    let subrole: String?
    let minimized: Bool
    let fullscreen: Bool
    let frame: CGRect
    let windowID: CGWindowID?
    /// 是否有最小化按钮。真正的模态对话框没有这个按钮，这是区分
    /// 「误报成 AXDialog 的文档窗口」与「真·对话框」的关键依据。
    let hasMinimizeButton: Bool
    let hasCloseButton: Bool
    /// 不在 `kAXWindows` 列表里、靠远程 token 暴力枚举补发现的（通常是其他 Space 上的窗口）
    var viaBruteForce = false

    /// 在后台线程读取一个 AX 窗口元素的全部关注属性
    static func capture(_ element: AXUIElement, viaBruteForce: Bool = false) -> AXWindowSnapshot {
        AXWindowSnapshot(element: element,
                         title: element.stringAttribute(kAXTitleAttribute) ?? "",
                         role: element.stringAttribute(kAXRoleAttribute),
                         subrole: element.stringAttribute(kAXSubroleAttribute),
                         minimized: element.boolAttribute(kAXMinimizedAttribute) ?? false,
                         fullscreen: element.boolAttribute(kAXFullScreenAttributeName) ?? false,
                         frame: element.rectAttribute() ?? .zero,
                         windowID: element.cgWindowID,
                         hasMinimizeButton: element.elementAttribute(kAXMinimizeButtonAttribute) != nil,
                         hasCloseButton: element.elementAttribute(kAXCloseButtonAttribute) != nil,
                         viaBruteForce: viaBruteForce)
    }
}

/// 一个真实窗口。
///
/// **身份 = `AXUIElement`**（Swift 里它自带 Hashable/Equatable）。
/// 不用 CGWindowID 做身份，因为少数窗口通过私有 API 也取不到 CGWindowID。
final class AXWindow {
    let axElement: AXUIElement
    let pid: pid_t
    let runningApp: NSRunningApplication

    /// 可能为 nil；仅用于截图与 Space 判定，取不到时降级为图标占位
    private(set) var cgWindowID: CGWindowID?

    var title: String
    var isMinimized: Bool
    var isFullscreen: Bool
    var frame: CGRect
    /// 每次呼出面板前由 `SpaceProbe` 刷新
    var isOnCurrentSpace: Bool = true
    /// 连续多少轮「读取成功但没出现」。用于容忍 AX 偶发抖动，
    /// 只有连续缺席才真正删除，避免删了又加导致窗口被追加到 MRU 末尾。
    var missCount = 0

    var appName: String { runningApp.localizedName ?? "?" }
    var appIcon: NSImage? { runningApp.icon }

    /// 面板上显示的标题。AX 标题只需辅助功能权限即可读到（不像 kCGWindowName 需要屏幕录制）；
    /// 个别窗口确实没有标题，退化为应用名。
    var displayTitle: String { title.isEmpty ? appName : title }

    var displayState: WindowDisplayState {
        if isMinimized { return .minimized }
        if runningApp.isHidden { return .appHidden }
        if isFullscreen { return .fullscreen }
        return isOnCurrentSpace ? .visible : .otherSpace
    }

    init(snapshot: AXWindowSnapshot, runningApp: NSRunningApplication) {
        self.axElement = snapshot.element
        self.pid = runningApp.processIdentifier
        self.runningApp = runningApp
        self.cgWindowID = snapshot.windowID
        self.title = snapshot.title
        self.isMinimized = snapshot.minimized
        self.isFullscreen = snapshot.fullscreen
        self.frame = snapshot.frame
    }

    /// 用新一轮枚举结果更新可变字段
    func apply(_ snapshot: AXWindowSnapshot) {
        title = snapshot.title
        isMinimized = snapshot.minimized
        isFullscreen = snapshot.fullscreen
        frame = snapshot.frame
        // CGWindowID 必须每轮都更新，不能只在首次为空时赋值。
        // 窗口的 CGWindowID 并非终生不变（应用重建 backing store、跨空间移动都可能换号），
        // 一旦记住了过期的号，缩略图就会去抓另一个窗口的画面——
        // 表现就是「两张卡片缩略图一样、标题却不同」。
        if let id = snapshot.windowID { cgWindowID = id }
    }
}

// MARK: - 过滤

/// 决定哪些 AX 元素算「用户心目中的窗口」。
///
/// 实测背景：旧的 CGWindowList 方案只按 `layer == 0` + 尺寸过滤，会混入
/// Lightroom Classic 的 1920×70 / 1920×150 工具条、QSpace Pro 的 100×128 小面板等。
/// AX 的 subrole 才是区分「文档窗口」与「工具面板」的正确依据。
enum WindowFilter {

    /// 尺寸兜底。主过滤靠 subrole 与最小化按钮，所以阈值可以比旧实现放得低。
    static let minSize = CGSize(width: 40, height: 40)

    /// 判定规则（由 `--diagnose` 的实测数据得出，不要凭直觉改）：
    ///
    /// 1. `role` 必须是 `AXWindow`。
    /// 2. `subrole == AXStandardWindow` 直接通过。
    /// 3. 否则看**有没有最小化按钮**。
    ///
    /// 第 3 条是关键。实测发现相当多应用把普通文档窗口的 subrole 报成 `AXDialog`
    /// （Typora 的 5 个 .md 文档窗口、Lightroom 主窗口、Telegram、Activity Monitor 都是），
    /// 只按 subrole 过滤会把它们全部误杀。而**真正的模态对话框没有最小化按钮**，
    /// 所以「有最小化按钮」能干净地把「误报成 Dialog 的文档窗口」和「真·对话框」分开。
    ///
    /// 反向验证：QSpace Pro 那个 1920×1080 无标题的幽灵窗口
    /// （subrole=AXUnknown，既没有最小化按钮也没有关闭按钮）会被正确排除。
    static func accepts(_ s: AXWindowSnapshot) -> Bool {
        guard s.role == kAXWindowRole else { return false }
        guard s.subrole == kAXStandardWindowSubrole || s.hasMinimizeButton else { return false }
        // 最小化窗口的 frame 可能是 0 或屏幕外坐标，不能用尺寸否决它
        if s.minimized { return true }
        return s.frame.width >= minSize.width && s.frame.height >= minSize.height
    }

    /// 交叉校验：AX 窗口对应的 CGWindow level 必须是 0（普通窗口层）。
    /// 工具面板通常在 floating level。取不到 level 时（最小化 / 其他 Space）不否决。
    static func passesLevelCheck(_ windowID: CGWindowID?, levels: [CGWindowID: Int]) -> Bool {
        guard let windowID, let level = levels[windowID] else { return true }
        return level == 0
    }

    static func apply(_ snapshots: [AXWindowSnapshot], levels: [CGWindowID: Int]) -> [AXWindowSnapshot] {
        snapshots.filter { accepts($0) && passesLevelCheck($0.windowID, levels: levels) }
    }
}
