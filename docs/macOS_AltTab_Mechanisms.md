# macOS 平台类似 AltTab 软件核心机制与技术架构深度剖析

本技术报告系统性梳理在 macOS 平台上从零设计并实现一款现代化、高性能窗口切换器（类似 [AltTab](https://github.com/lwouis/alt-tab-macos) 或 [SwiftAltTab](https://github.com/)）所需掌握的系统机制、核心框架、底层 API（含公开与私有接口）以及实际工程落地的踩坑经验。

---

## 目录

1. [核心认知与设计哲学差异](#1-核心认知与设计哲学差异)
2. [总体架构与数据流](#2-总体架构与数据流)
3. [机制一：全局事件捕获与按键拦截 (CGEventTap)](#3-机制一全局事件捕获与按键拦截-cgeventtap)
4. [机制二：窗口发现、过滤与元数据提取 (CGWindow & AX)](#4-机制二窗口发现过滤与元数据提取-cgwindow--ax)
5. [机制三：跨桌面 (Spaces) 与全屏应用的深水区](#5-机制三跨桌面-spaces-与全屏应用的深水区)
6. [机制四：实时响应与内存窗口状态机 (Lifecycle & WindowStore)](#6-机制四实时响应与内存窗口状态机-lifecycle--windowstore)
7. [机制五：窗口缩略图生成技术 (Thumbnail Capture)](#7-机制五窗口缩略图生成技术-thumbnail-capture)
8. [机制六：窗口精确激活与焦点控制 (Focus & Raising)](#8-机制六窗口精确激活与焦点控制-focus--raising)
9. [机制七：全屏浮层界面呈现 (HUD Overlay Window)](#9-机制七全屏浮层界面呈现-hud-overlay-window)
10. [机制八：TCC 权限系统、代码签名与分发模型](#10-机制八tcc-权限系统代码签名与分发模型)
11. [关键私有 API 汇总与稳定性防御](#11-关键私有-api-汇总与稳定性防御)

---

## 1. 核心认知与设计哲学差异

### 1.1 应用为中心 vs 窗口为中心
- **Windows 的设计模型**：原生采用**以窗口为中心（Window-Centric）**的模型。每个独立的文档、浏览器实例都是顶层窗口任务，`Alt + Tab` 遍历的是所有顶级窗口句柄（`HWND`）。
- **macOS 的设计模型**：深度遵循**以应用为中心（Application-Centric）**的模型。系统级 `Cmd + Tab` 切换的是运行中的应用程序（`NSRunningApplication`），而不是具体的窗口。应用在没有开启任何窗口时依然可以驻留后台；同一应用的多个窗口由 `Cmd + ~` 或 App Exposé 处理。

### 1.2 系统 API 的结构性缺失
macOS **没有提供任何统一的高层公共 API**，可以一步到位获取：
*“当前所有空间（Spaces）中所有窗口的列表、Z-Order 层级、真实标题、缩略图快照与控制句柄”*。

因此，开发类 AltTab 软件的技术本质，是在 **CoreGraphics (WindowServer)**、**Accessibility (HIServices)**、**ScreenCaptureKit** 以及私有框架 **SkyLight** 之间搭建状态映射网。

---

## 2. 总体架构与数据流

一个鲁棒的高性能 AltTab 架构通常遵循如下单向数据流拓扑：

```mermaid
flowchart TD
    subgraph InputLayer ["输入层 (Input Layer)"]
        ET["CGEventTap (Option+Tab / Flags)"]
        Carbon["Carbon Hotkey (降级兜底)"]
        Watchdog["ModifierWatchdog (轮询 flagsState 兜底)"]
    end

    subgraph Controller ["控制器层 (Controller)"]
        Switcher["SwitcherController (状态机)"]
    end

    subgraph Store ["数据与状态层 (Data & State Store)"]
        WS["WindowStore (MRU 唯一真相源, 主线程)"]
        Probe["SpaceProbe (CGWindowList 快照 + Space 检测)"]
    end

    subgraph Worker ["异步工作层 (Background Workers)"]
        AppRec["AppRecord (单 App AX 上下文)"]
        AXW["AXWorker (专用线程 + 0.25s 超时预算)"]
        AXObs["AXObserver (窗口生命周期通知)"]
    end

    subgraph UI ["视图与渲染层 (Presentation)"]
        Panel["NSPanel (Level: PopUpMenu, fullScreenAuxiliary)"]
        Thumbs["ThumbnailEngine (ScreenCaptureKit / CGSHWCapture)"]
    end

    ET -->|HotkeyEvent| Switcher
    Carbon -.->|降级事件| Switcher
    Watchdog -.->|修饰键释放事件| Switcher

    Switcher -->|呼出查询| WS
    WS -->|渲染模型| Panel
    Panel -->|异步获取| Thumbs

    Probe -->|增量同步| WS
    AppRec -->|增量事件| WS
    AXW --> AppRec
    AXObs --> AppRec
```

---

## 3. 机制一：全局事件捕获与按键拦截 (CGEventTap)

### 3.1 为什么必须用 CGEventTap？
macOS 提供了多种事件监听手段，但能力维度差异巨大：

| API / 机制 | 是否可截断/吞噬事件 | 监听修饰键释放 | 捕获系统级快捷键 | 权限要求 |
| :--- | :--- | :--- | :--- | :--- |
| `NSEvent.addGlobalMonitor` | ❌ 否（纯被动监听） | ❌ 不灵敏 | ❌ 无法拦截系统组合键 | 基础权限 |
| **`CGEventTap`** | **✅ 是（Active Filter）** | **✅ 是（flagsChanged）** | **✅ 是（可覆盖绝大部分按键）** | **辅助功能 (Accessibility)** |
| `Carbon RegisterEventHotKey` | ✅ 是（消费热键） | ❌ 无法感知 Modifier 松开 | ⚠️ 部分被系统保护 | 免特殊权限 |

**关键需求**：
1. **吞噬事件**：当用户按下 `Option + Tab` 时，该按键事件**绝不能漏进当前聚焦的前台应用**（否则在代码编辑器或终端中会打出制表符或引发冲突）。
2. **修饰键状态监听**：AltTab 的核心交互是“按住 Option 呼出，点按 Tab 移动，**松开 Option 即刻切换**”。必须监听 `kCGEventFlagsChanged` 中修饰键掩码的清除动作。

### 3.2 实现要点与 API 细节
- **创建接口**：
  ```swift
  let eventTap = CGEventTapCreate(
      .cghidEventTap,                      // 尽量靠近硬件输入流位置
      .headInsertEventTap,                 // 插入到过滤器链的最前端
      .defaultTap,                         // Active 模式，允许修改或丢弃事件
      (1 << CGEventType.keyDown.rawValue) |
      (1 << CGEventType.keyUp.rawValue) |
      (1 << CGEventType.flagsChanged.rawValue),
      eventCallback,
      refcon
  )
  ```
- **挂载 RunLoop**：通过 `CFMachPortCreateRunLoopSource` 将其挂载到 `CFRunLoopGetCurrent()`。
- **系统自动 Disable 防御**：如果回调处理耗时过长，macOS 内核会临时停用该 Tap（收到 `kCGEventTapDisabledByTimeout`）。回调内必须捕获该事件并调用 `CGEventTapEnable(tap, true)` 重新激活。
- **权限降级设计**：若用户未授予 Accessibility 权限，应用不应直接崩溃，应降级为 Carbon API（`RegisterEventHotKey`），提示用户授权；检测到权限开通后热更新回 `CGEventTap`。
- **释放兜底机制（Watchdog）**：在系统卡顿或快速连击时，`flagsChanged` 偶发丢失。可通过一个极轻量的高频定时器（10-30ms）轮询免权限的 `CGEventSource.flagsState(.combinedSessionState)`，比对 Option 键物理按下状态。

---

## 4. 机制二：窗口发现、过滤与元数据提取 (CGWindow & AX)

### 4.1 双 API 协同工作模型

```mermaid
flowchart LR
    A["CoreGraphics (CGWindowList)"] -->|提供 CGWindowID / 几何尺寸 / Layer / PID| C["窗口统一模型 (AXWindow)"]
    B["Accessibility (AXUIElement)"] -->|提供 真实标题 / Role / 最小化 / 激活句柄| C
    D["私有符号 _AXUIElementGetWindow"] -->|打通二者映射壁垒| C
```

1. **`CGWindowListCopyWindowInfo`（宏观视角）**
   - **作用**：向 `WindowServer` 请求当前渲染管线的窗口字典快照。
   - **选项**：`kCGWindowListOptionOnScreenOnly`（仅当前屏幕与桌面）与 `kCGWindowListOptionAll`（跨空间全量）。
   - **过滤指标**：
     - `kCGWindowLayer == 0`：必须严格限制在标准窗口层。过滤掉 Dock（层级 20）、菜单栏（层级 24）、桌面壁纸（负层级）、浮动面板等。
     - `kCGWindowAlpha > 0.01`：过滤完全透明的幽灵辅助窗口。
     - 尺寸过滤：排除宽高小于 `100x100` 的像素探针或辅助组件。
2. **`AXUIElement`（微观操纵视角）**
   - **作用**：通过宿主 App 的 PID 创建应用根元素 `AXUIElementCreateApplication(pid)`，查询其子 UI 树。
   - **核心属性**：
     - `kAXRoleAttribute`：通常应为 `kAXWindowRole`。
     - `kAXSubroleAttribute`：通常为 `kAXStandardWindowSubrole`。
     - `kAXTitleAttribute`：获取应用窗口真实标题。
     - `kAXMinimizedAttribute`：是否最小化在 Dock 中。

### 4.2 真实世界的脏数据与过滤坑点
- **`AXDialog` 误杀陷阱**：在现实测试中，大量知名应用（如 JetBrains 全系列、Electron 应用、Qt 应用甚至 Apple 自带应用）会将普通主编辑窗口的 Subrole 误报为 `AXDialog`。
- **最佳实践过滤规则**：
  > 窗口必须是 `AXStandardWindow` **或者** 具备**最小化按钮（`kAXMinimizeButtonAttribute`）**。因为真正的模态警告弹窗通常没有最小化按钮，而错误标记为 Dialog 的文档窗口依然具备完整的红黄绿控制按钮。

### 4.3 核心技术断层：如何打通 CGWindowID 与 AXUIElement？
- **为什么需要打通？**
  - 要控制窗口对焦、最小化、关闭，必须持有 `AXUIElement`。
  - 要生成窗口缩略图、获知 Z-Order，必须持有 `CGWindowID`。
- **解决方案**：
  - **公开 API 方法（不可靠）**：比对 PID + 几何坐标（`kAXPositionAttribute` / `kAXSizeAttribute` 对齐 `kCGWindowBounds`）。在多显示器、动画过渡、窗口堆叠时存在极高碰撞率。
  - **私有 C 符号（工业界标准解法）**：
    ```c
    AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *outWindowID);
    ```
    该符号直接驻留在 `ApplicationServices` 中，通过 Swift 的 `@_silgen_name("_AXUIElementGetWindow")` 声明即可直接调用，准确率 100%。

---

## 5. 机制三：跨桌面 (Spaces) 与全屏应用的深水区

这是 macOS 窗口管理工具中最复杂、苹果封锁最严密的领域。

### 5.1 苹果系统的“AX 静默盲区”
当 macOS 切换到一个独立桌面（Space）或全屏应用（每个全屏应用独占一个独立 Space）时：
- 对非当前 Space 运行的 App 调用 `AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, ...)`，系统会**静默返回成功状态（`noErr`）但列表为空数组 `[]`**！
- 只有当前 Space 上的窗口和处于 Dock 中的最小化窗口会被 AX 返回。
- 如果错误地把 `[]` 当作“应用所有窗口已关闭”，会导致每次切换桌面时，其他桌面的窗口全部被移出 MRU 缓存，切回来时全部被追加到末尾，彻底破坏使用体验。

### 5.2 解决方案与私有框架 SkyLight

```mermaid
sequenceDiagram
    participant P as SpaceProbe
    participant CG as CGWindowList
    participant SL as SkyLight (Private)
    participant AX as AXUIElement

    P->>CG: CGWindowListCopyWindowInfo(.optionAll)
    CG-->>P: 返回所有存活 CGWindowID 列表
    P->>SL: CGSCopySpacesForWindows(conn, [CGWindowID])
    SL-->>P: 返回每个窗口关联的 Space ID 数组
    Note over P,SL: 空数组 = orderOut 隐藏窗(如微信后台窗)，直接剔除
    P->>AX: 匹配内存模型
    alt 窗口不在模型中 (其他 Space 的窗口)
        P->>AX: _AXUIElementCreateWithRemoteToken(pid, id) 暴力枚举探针
        AX-->>P: 构造出离屏窗口的 AX 元素
    end
```

1. **`CGSCopySpacesForWindows`（归属空间识别）**
   - 链接私有框架 `/System/Library/PrivateFrameworks/SkyLight.framework`。
   - 提取每个窗口的 Space ID 归属，从而实现“仅显示当前 Space 窗口”或“显示所有 Space 窗口”的过滤设置。
   - **过滤隐藏窗**：如果返回的 Space 列表为空，说明该窗口处于 `orderOut` 状态（例如已关闭的文档窗口残留句柄、某些通讯软件的后台隐藏面板），必须果断丢弃。
2. **`_AXUIElementCreateWithRemoteToken`（远程 Token 探针）**
   - 为了把其他 Space 上未被 `kAXWindows` 暴露的窗口挖出来，AltTab 采用了基于 Remote Token 的机制：
     ```c
     AXError _AXUIElementCreateWithRemoteToken(pid_t pid, int elementId, AXUIElementRef *outElement);
     ```
   - 针对 CG 证明存活但 AX 未报告的 App，从 `0` 开始递增试探 Element ID，快速构造探测元素并读取 `_AXUIElementGetWindow`，从而在后台为跨空间窗口建立完整的控制上下文。

---

## 6. 机制四：实时响应与内存窗口状态机 (Lifecycle & WindowStore)

### 6.1 为什么必须维护常驻内存缓存？
在呼出切换界面的那一瞬间（用户敲下 Tab），响应延迟必须在 **16ms（1 帧）** 以内。
如果在呼出时才去遍历系统数十个进程的 AX 属性，会产生 **200ms~2000ms 的严重卡顿**。因此必须在后台构建**事件驱动型的内存状态机（In-Memory WindowStore）**。

### 6.2 多级监听体系

```mermaid
graph TD
    subgraph SystemEvents ["系统应用级通知 (NSWorkspace)"]
        W1[didLaunchApplication]
        W2[didTerminateApplication]
        W3[didActivateApplication - 更新 MRU 首位]
        W4[didHideApplication / didUnhideApplication]
        W5[activeSpaceDidChange - 空间切换]
    end

    subgraph WindowEvents ["窗口细粒度通知 (AXObserver)"]
        O1[kAXWindowCreatedNotification]
        O2[kAXUIElementDestroyedNotification]
        O3[kAXFocusedWindowChangedNotification]
        O4[kAXWindowMiniaturizedNotification]
        O5[kAXWindowDeminiaturizedNotification]
        O6[kAXTitleChangedNotification]
    end

    SystemEvents --> WS[WindowStore]
    WindowEvents --> WS
```

### 6.3 稳定性与性能的核心不变量
1. **AXWorker 线程隔离与强制超时**：
   - AX 的 IPC（进程间通信）机制本质是同步阻塞调用。如果某个应用挂起或未响应（Beachball），查询该应用的 AX 属性会导致线程**永久死锁**或阻塞数分钟。
   - **必须**在后台专用串行/并发队列中执行 AX 调用，**绝对禁止在主线程发起任何 AX 属性查询**。
   - 为每个 App 句柄显式设置超时上限：
     ```swift
     AXUIElementSetMessagingTimeout(appElement, 0.25) // 0.25 秒无响应直接超时跳过
     ```
2. **快速谎言与容差机制（Tombstone & Miss Count）**：
   - 现代大型应用（尤其是重负载下的 Chrome/Electron、IntelliJ IDEA/JVM）在自身垃圾回收或主线程卡顿时，AX 会**瞬时返回空列表或元素失效**。
   - 不能一收到空就立即从 MRU 列表中删除该窗口。应引入 `missCount`（容忍 2~3 轮对账缺席），并在真正删除时设立“墓碑记录”（记录 PID + CGWindowID 曾占有的位置索引）。一旦该窗口恢复响应，优先将其复活回原位次，避免窗口被误挪到队列末端。
3. **呼出面板期间冻结重排（Freeze Ordering）**：
   - 当面板处于显示（Visible）状态时，必须设置 `freezeOrdering = true`。用户在切换窗口、触发焦点移动时，底层的激活通知会不断涌入；如果不冻结排序，用户眼前的网格列表会动态跳动，导致光标错位。

---

## 7. 机制五：窗口缩略图生成技术 (Thumbnail Capture)

展示窗口的高清实时预览是 AltTab 区别于系统原生切换器的核心体验。

### 7.1 截图方案对比

| 方案 | 引入版本 | 优势 | 劣势 |
| :--- | :--- | :--- | :--- |
| **`ScreenCaptureKit`** (`SCScreenshotManager`) | macOS 12.3+ | 官方推荐、GPU 硬件加速、低能耗、支持单个后台窗口过滤捕获 (`SCContentFilter`) | 无法截取最小化窗口及跨 Space 离屏窗口的画面 |
| **`CGWindowListCreateImage`** | 早期遗留 | 公开 API，简单易用 | CPU 开销大，已被标为弃用，跨空间窗口基本返回空白 |
| **`CGSHWCaptureWindowList`** | 私有 (SkyLight) | **最强捕获能力**：WindowServer 底层硬件缓存，可截取所有 Space 以及最小化窗口 | 私有未公开，需自行绑定底层 C 符号 |

### 7.2 私有截图 API 实现示例
```swift
@_silgen_name("CGSHWCaptureWindowList")
func CGSHWCaptureWindowList(
    _ cid: Int32,
    _ windowList: UnsafeMutablePointer<Int32>,
    _ count: Int32,
    _ options: UInt32
) -> Unmanaged<CFArray>?
```
该 API 接收一组 `CGWindowID`，返回对应的硬件捕获表面。在实测中，对包含 20 个跨空间及最小化窗口的环境，公开 API 通常只能捕获到个位数的可见窗口，而 `CGSHWCaptureWindowList` 能完整抓取所有窗口内容。

### 7.3 缩略图生成性能策略
- **不可在面板呼出时批量截图**：如果在用户按住快捷键的一刹那并发对 30 个窗口发起截图，会引发 GPU/CPU 瞬间抖动导致掉帧。
- **离屏增量捕获与内存缓存**：
  - 维护一个 LRU 内存缩略图缓存池。
  - 仅在窗口失去焦点、或监听到 `kAXWindowDeminiaturizedNotification` 等窗口内容发生大变化的节点，在后台低优先级线程异步更新对应窗口的缓存缩略图。

---

## 8. 机制六：窗口精确激活与焦点控制 (Focus & Raising)

在用户松开修饰键选定目标窗口后，将该窗口置于最前台的操作并非简单的 `activate()`，需要经过精细编排：

```mermaid
sequenceDiagram
    participant User as 用户松开按键
    participant App as NSRunningApplication
    participant AX as AXUIElement

    User->>App: 1. 检查是否处于隐藏状态
    alt isHidden == true
        User->>App: app.unhide()
    end
    User->>App: 2. app.activate(options: .activateIgnoringOtherApps)
    User->>AX: 3. 检查是否最小化 (kAXMinimizedAttribute)
    alt isMinimized == true
        User->>AX: 设置 kAXMinimizedAttribute = false
    end
    User->>AX: 4. AXUIElementPerformAction(axWindow, kAXRaiseAction)
    User->>AX: 5. 设置 kAXMainAttribute = true
    Note over AX: 仅抬起被选中的窗口，防止应用的所有平铺窗口被一同带出
```

### 8.1 为什么不能只调用 `app.activate()`？
如果一个应用（如 Safari 或 Finder）在后台打开了 5 个平铺在不同位置的窗口，直接调用 `app.activate()` 会使该应用的**所有 5 个窗口全部被提到最前排**，破坏用户原有的桌面布局。
**正确姿势**：
先调用 `app.activate()`，然后立刻针对目标窗口的 `AXUIElement` 触发 `kAXRaiseAction` 并赋予 `kAXMainAttribute = true`，确保仅有用户选中的特定窗口被置顶。

### 8.2 跨 Space 跳转的交互连带
如果目标窗口位于另一个 Space，macOS 在执行 `AXRaise` 或 `activate` 时，系统窗口管理器会自动执行桌面滑动的过渡动画，跳转到对应的虚拟桌面或全屏 Space。

---

## 9. 机制七：全屏浮层界面呈现 (HUD Overlay Window)

### 9.1 NSWindow 关键属性配置
Switcher 面板必须在所有全屏应用、游戏、锁屏边缘甚至是菜单栏之上平滑弹出：

```swift
let panel = NSPanel(
    contentRect: .zero,
    styleMask: [.borderless, .nonactivatingPanel],
    backing: .buffered,
    defer: false
)

// 1. 窗口层级：位于普通窗口之上，略低于屏幕保护/锁屏
panel.level = .popUpMenu

// 2. 集合行为：极其关键的四项标志位
panel.collectionBehavior = [
    .canJoinAllSpaces,      // 避免跟随桌面滑动，常驻在当前物理显示器
    .fullScreenAuxiliary,   // 核心！允许面板悬浮在原生 Full-Screen Space 应用之上！
    .ignoresCycle,          // 不被系统的 Cmd+` 窗口轮巡捕捉
    .stationary             // Mission Control 时不参与窗口排布
]

panel.isOpaque = false
panel.backgroundColor = .clear
panel.hasShadow = true
```

> **核心陷阱：`.fullScreenAuxiliary`**
> 如果缺少 `.fullScreenAuxiliary` 标志，当用户在原生全屏（如全屏 Xcode、全屏浏览器）中按下 `Option + Tab` 时，macOS 会**强制将屏幕切回桌面 1**，然后再弹出面板，造成严重的视觉混乱。该标志位是允许面板附着于全屏 Space 的唯一官方通行证。

### 9.2 焦点模型控制
- 面板类型应采用 `NSPanel` 配合 `.nonactivatingPanel` 风格掩码。
- 呼出时不要使用激进的 `makeKeyAndOrderFront` 强行抢走原应用的 Sub-Focus，面板只需要实现 `canBecomeKeyWindow = true`，由 `CGEventTap` 直接把方向键、回车、数字直达键路由给 `SwitcherController`。

---

## 10. 机制八：TCC 权限系统、代码签名与分发模型

### 10.1 权限要求与用户引导

| 权限分类 | 对应 TCC 权限服务 | 影响功能 | 授权生效时效 |
| :--- | :--- | :--- | :--- |
| **辅助功能 (Accessibility)** | `kTCCServiceAccessibility` | 全局键盘拦截 (`CGEventTap`)、窗口元数据读取 (`AXUIElement`)、窗口控制 (`AXRaise`) | **即时生效**，无需重启进程 |
| **屏幕录制 (Screen Recording)** | `kTCCServiceScreenCapture` | 窗口实时预览缩略图生成 (`ScreenCaptureKit` / `CGSHWCapture`) | **必须重启进程**后系统才赋予权限 |

### 10.2 代码签名死穴：为什么开发时 TCC 权限总是频繁失效？
许多开发者在本地编写类似工具时，会遇到一个极其痛苦的问题：*“刚才在系统偏好设置中授权了辅助功能，重新编译一下，权限又没了！”*

- **原因机制**：
  macOS 的 TCC 数据库记录权限时，不是简单比对应用路径或 Bundle Identifier，而是比对代码签名的**指定要求（Designated Requirement）**。
  如果使用 Ad-hoc 签名（`codesign --sign -`），系统会将二进制文件的散列值（`cdhash`）作为识别凭证。**一旦修改一行代码重新编译，二进制 Hash 彻底改变，TCC 立即认为这是一个全新的未授权应用！**
- **解决方案**：
  必须在本地钥匙串生成一张**固定的自签名代码签名证书**（如 `SwiftAltTab Self Signed`）：
  ```bash
  codesign --force --deep --sign "SwiftAltTab Self Signed" build/SwiftAltTab.app
  ```
  使用固定证书签名后，指定要求会固定为 `identifier "com.xxx" and certificate leaf = HASH(...)`，从此代码任意重建，TCC 授权永久保持有效。

### 10.3 沙盒与分发策略
- **不可上架 Mac App Store (MAS)**：
  - Apple 规定上架 MAS 的应用必须开启 App Sandbox。
  - 沙盒安全机制严格禁止 `CGEventTap` 全局按键注入/拦截、跨进程注入 Accessibility 树控制其他应用、以及读取非自身窗口的图像缓存。
- **正确分发方式**：
  - 独立发布（Notarized DMG / Zip）。
  - 使用 Apple Developer ID 证书签名，并经由苹果后台完成 `notarytool` 自动化公证，避免被 Gatekeeper 拦截。
- **后台常驻配置**：
  - 在 `Info.plist` 中配置 `<key>LSUIElement</key><true/>`。使应用自身不会在系统 Dock 栏和系统原生 `Cmd+Tab` 中出现，避免自己切换到自己。

---

## 11. 关键私有 API 汇总与稳定性防御

在构建极致体验的窗口切换器时，业界开源方案（AltTab、yabai、AeroSpace 等）普遍使用了一组经过多年验证的底层私有接口：

```swift
// 1. AX 元素映射到 CGWindowID (唯一可靠映射方案)
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

// 2. 跨空间暴力探针 (突破 kAXWindows 盲区)
@_silgen_name("_AXUIElementCreateWithRemoteToken")
func _AXUIElementCreateWithRemoteToken(_ pid: pid_t, _ id: Int32, _ element: UnsafeMutablePointer<AXUIElement?>) -> AXError

// 3. 提取窗口 Space 归属列表 (SkyLight 私有框架)
@_silgen_name("CGSCopySpacesForWindows")
func CGSCopySpacesForWindows(_ cid: Int32, _ mask: UInt32, _ wids: CFArray) -> Unmanaged<CFArray>?

// 4. 离屏全量窗口画面捕获 (突破 SCK 无法捕获最小化窗口的限制)
@_silgen_name("CGSHWCaptureWindowList")
func CGSHWCaptureWindowList(_ cid: Int32, _ wids: UnsafeMutablePointer<Int32>, _ count: Int32, _ options: UInt32) -> Unmanaged<CFArray>?
```

### 防御性设计准则
1. **直接符号链接与静态检查**：
   使用 `@_silgen_name` 或链接私有框架时，系统如果发生重命名，会在应用启动或链接阶段报错，而非隐蔽的内存踩踏。
2. **优雅降级策略**：
   - 当 `_AXUIElementCreateWithRemoteToken` 在未来 macOS 版本变更时，系统应自动降级为“仅管理当前 Space 的窗口”，保证核心功能可用。
   - 当 `CGSHWCaptureWindowList` 不可用时，自动降级为公开的 `ScreenCaptureKit`，仅放弃最小化窗口的动态缩略图。

---

## 12. 总结：核心技术选型推荐清单

如果你正准备基于 Swift 开发属于自己的原生切换器，推荐的技术栈基线如下：

- **开发语言**：Swift 5.9+（原生性能，零额外 Runtime）
- **UI 呈现**：AppKit (`NSPanel`) 作为容器窗口 + 纯代码 AutoLayout 或 SwiftUI 嵌入视图
- **事件层**：`CGEventTap`（为主）+ `ModifierWatchdog` 轮询（兜底）
- **窗口模型**：`CGWindowListCopyWindowInfo`（拓扑快照）+ `AXUIElement`（属性控制）+ `_AXUIElementGetWindow`（桥接）
- **多空间支持**：`SkyLight` 框架的 `CGSCopySpacesForWindows` + 远程 Token 探针
- **缩略图管线**：`ScreenCaptureKit`（公开标准）+ `CGSHWCaptureWindowList`（离屏全能）
- **安全与分发**：固定根证书本地代码签名 + Developer ID 公证分发（禁用 App Sandbox）
